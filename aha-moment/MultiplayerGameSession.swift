import Foundation
import ImmersiveRPCKit
import Observation
import simd

/// ネットワークで共有するゲームの最小状態。座標やモデルデータそのものは送らず、
/// 各端末が同じローカルアセットから再生する。
enum AhaRoundPhase: String, Codable, Sendable {
    case setup
    case running
    case completed
}

struct AhaRoundSnapshot: Codable, Sendable {
    let hostPeerID: Int
    let roundID: UUID
    let targetID: String
    let phase: AhaRoundPhase
}

struct AhaPeerRequest: Codable, Sendable {
    let peerID: Int
}

struct AhaAnswerRequest: Codable, Sendable {
    let peerID: Int
    let modelID: String
}

/// ホスト座標系で確定したオブジェクト／オクルージョンボックスの配置。
/// `run(transforming:)` の送信時に、各参加端末の座標系へ変換される。
/// simd_float4x4 はこのターゲットで Codable ではないため、列優先の16 Floatへ変換する。
struct AhaTransformMatrix: Codable, Sendable {
    private let values: [Float]

    init(_ matrix: simd_float4x4) {
        values = [
            matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z, matrix.columns.0.w,
            matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z, matrix.columns.1.w,
            matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z, matrix.columns.2.w,
            matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z, matrix.columns.3.w,
        ]
    }

    var simdMatrix: simd_float4x4 {
        guard values.count == 16 else { return matrix_identity_float4x4 }
        return simd_float4x4(columns: (
            SIMD4(values[0], values[1], values[2], values[3]),
            SIMD4(values[4], values[5], values[6], values[7]),
            SIMD4(values[8], values[9], values[10], values[11]),
            SIMD4(values[12], values[13], values[14], values[15])
        ))
    }
}

struct AhaObjectPlacement: Codable, Sendable {
    let objectID: String
    let matrix: AhaTransformMatrix

    init(objectID: String, matrix: simd_float4x4) {
        self.objectID = objectID
        self.matrix = AhaTransformMatrix(matrix)
    }
}

struct AhaOcclusionBoxPlacement: Codable, Sendable {
    let id: UUID
    let matrix: AhaTransformMatrix

    init(id: UUID, matrix: simd_float4x4) {
        self.id = id
        self.matrix = AhaTransformMatrix(matrix)
    }
}

struct AhaPlacementSnapshot: Codable, Sendable {
    let objects: [AhaObjectPlacement]
    let occlusionBoxes: [AhaOcclusionBoxPlacement]
    /// 座標共有の精度を目視確認するための、球＋立方体マーカーのルート変換。
    let coordinateValidationMarker: AhaTransformMatrix?

    init(
        objects: [AhaObjectPlacement],
        occlusionBoxes: [AhaOcclusionBoxPlacement],
        coordinateValidationMarker: simd_float4x4? = nil
    ) {
        self.objects = objects
        self.occlusionBoxes = occlusionBoxes
        if let coordinateValidationMarker {
            self.coordinateValidationMarker = AhaTransformMatrix(coordinateValidationMarker)
        } else {
            self.coordinateValidationMarker = nil
        }
    }
}

/// ゲーム進行の唯一の決定者。ホストだけがスナップショットを配信し、参加者は要求のみ送る。
@MainActor
@Observable
final class MultiplayerGameSession {
    private weak var gameManager: GameManager?
    private weak var rpcModel: RPCModel?

    private(set) var hostPeerID: Int?
    private(set) var latestSnapshot: AhaRoundSnapshot?
    /// アプリ側で座標共有の開始・完了を一元管理するときに表示する失敗理由。
    private(set) var coordinateSharingError: String?
    /// ホスト空間のまま保持する正本。参加端末へ送る瞬間にだけ座標変換する。
    private var authoritativePlacement: AhaPlacementSnapshot?

    var isHosting: Bool {
        guard let rpcModel, let hostPeerID else { return false }
        return rpcModel.mcPeerIDUUIDWrapper.mine.hash == hostPeerID
    }

    /// 未接続の単独準備時またはゲームホストだけが、実空間の配置を変更できる。
    var canEditPlacement: Bool {
        hostPeerID == nil || isHosting
    }

    /// 画面では「配置する人」と表現し、ホストという役割を操作させない。
    var hasPlacementOwner: Bool { hostPeerID != nil }

    func attach(gameManager: GameManager, rpcModel: RPCModel) {
        self.gameManager = gameManager
        self.rpcModel = rpcModel
        print("🧭 [座標共有][初期化] ゲーム同期を接続しました: localPeer=\(rpcModel.mcPeerIDUUIDWrapper.mine.hash)")
    }

    /// 実物へ最初に重ね合わせる人が、配置とゲーム進行の決定権を持つ。
    /// 通信上のホストは必要だが、利用者にホスト選択を要求しない。
    func beginPlacement() {
        guard hostPeerID == nil, let gameManager, let rpcModel else {
            print("🧭 [配置同期][開始不可] すでに配置担当がいる、またはゲーム同期の初期化前です")
            return
        }
        let placementOwnerID = rpcModel.mcPeerIDUUIDWrapper.mine.hash
        print("🧭 [配置同期][配置担当を決定] peer=\(placementOwnerID), 接続中Peer=\(rpcModel.mcPeerIDUUIDWrapper.standby.map(\.hash))")
        // 配置開始は正解選択ではない。ゲームを開始する瞬間に改めてランダム選択する。
        publish(AhaRoundSnapshot(
            hostPeerID: placementOwnerID,
            roundID: UUID(),
            targetID: gameManager.targetId,
            phase: .setup
        ))
    }

    /// 配置担当が接続済みの1台を指定し、両端末の ImmersiveRPCKit 座標合わせを同時に開始する。
    /// 相手選択を片側だけで完結させることで、両端末の peer ID 初期化漏れを防ぐ。
    func beginCoordinateSharing(with peerID: Int) {
        guard isHosting, let rpcModel else {
            coordinateSharingError = "配置担当端末から開始してください。"
            return
        }
        let connectedPeerIDs = rpcModel.mcPeerIDUUIDWrapper.standby.map(\.hash)
        guard connectedPeerIDs == [peerID] else {
            coordinateSharingError = "座標共有は接続済みの相手1台とのみ開始できます。現在の接続数: \(connectedPeerIDs.count)"
            return
        }

        coordinateSharingError = nil

        let myID = rpcModel.mcPeerIDUUIDWrapper.mine.hash
        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(
            .initMyPeer(.init(peerId: myID))
        ))
        _ = rpcModel.run(remoteOnly: CoordinateTransformEntity.request(
            .initMyPeer(.init(peerId: peerID)), to: peerID
        ))

        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(
            .initOtherPeer(.init(peerId: peerID))
        ))
        _ = rpcModel.run(remoteOnly: CoordinateTransformEntity.request(
            .initOtherPeer(.init(peerId: myID)), to: peerID
        ))

        let localState: CoordinateTransforms.CoordinateSession.PreparationState =
            myID > peerID ? .getTransformMatrixHost : .getTransformMatrixClient
        let remoteState: CoordinateTransforms.CoordinateSession.PreparationState =
            myID > peerID ? .getTransformMatrixClient : .getTransformMatrixHost

        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(
            .setState(.init(state: localState))
        ))
        _ = rpcModel.run(remoteOnly: CoordinateTransformEntity.request(
            .setState(.init(state: remoteState)), to: peerID
        ))
    }

    /// 両端末の指先位置を同時に採取する。Peer ID が大きい側だけが開始できる。
    func captureCoordinateSample() {
        guard let rpcModel,
              let coordinateTransforms = gameCoordinateTransforms,
              coordinateTransforms.session.state == .getTransformMatrixHost,
              !coordinateTransforms.session.requestedTransform,
              let otherPeerID = coordinateOtherPeerID else {
            coordinateSharingError = "座標共有の開始状態または相手との接続を確認してください。"
            return
        }

        // sync により自端末と相手端末の双方で requestedTransform が立ち、
        // Immersive Space 上の右人差し指を同時に 3 秒後に採取する。
        let result = rpcModel.run(sync: CoordinateTransformEntity.request(
            .requestTransform,
            to: otherPeerID
        ))
        if case .failure(let error) = result {
            coordinateSharingError = error.message
        }
    }

    /// 必要点数の採取が終わったら、座標共有の開始側で計算・行列保存・完了状態を両端末に反映する。
    func finishCoordinateSharing() {
        guard let rpcModel,
              let coordinateTransforms = gameCoordinateTransforms,
              coordinateTransforms.session.state == .confirm,
              coordinateTransforms.session.isHost,
              let otherPeerID = coordinateOtherPeerID else { return }

        let calculate = rpcModel.run(sync: CoordinateTransformEntity.request(
            .clacAffineMatrix,
            to: otherPeerID
        ))
        guard case .success = calculate else {
            if case .failure(let error) = calculate {
                coordinateSharingError = error.message
            }
            return
        }

        let setAffine = rpcModel.run(sync: CoordinateTransformEntity.request(
            .setAffineMatrix,
            to: otherPeerID
        ))
        guard case .success = setAffine else {
            if case .failure(let error) = setAffine {
                coordinateSharingError = error.message
            }
            return
        }

        let setPrepared = rpcModel.run(sync: CoordinateTransformEntity.request(
            .setState(.init(state: .prepared)),
            to: otherPeerID
        ))
        if case .failure(let error) = setPrepared {
            coordinateSharingError = error.message
        }
    }

    /// 途中で失敗した座標共有を両端末で破棄する。保存済みの変換行列も残さない。
    func resetCoordinateSharing() {
        guard let rpcModel else { return }
        gameManager?.clearCoordinateValidationMarker()
        coordinateSharingError = nil
        let otherPeerID = coordinateOtherPeerID
        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.resetPeer))
        if let otherPeerID {
            _ = rpcModel.run(remoteOnly: CoordinateTransformEntity.request(
                .resetPeer,
                to: otherPeerID
            ))
        }
    }

    /// Immersive RPC Kit 標準 UI が座標変換行列を保存した後に呼ぶ。
    /// 配置した端末は確定配置を送信し、もう一方は自動的に受信を要求する。
    func coordinateSharingDidPrepare() {
        guard let coordinateTransforms = gameCoordinateTransforms,
              coordinateTransforms.session.state == .prepared
        else {
            print("🧭 [座標共有][準備完了を無視] state=prepared ではありません")
            return
        }

        let peerID = coordinateTransforms.session.otherPeerId
        guard coordinateTransforms.session.isOtherPeerInitialized,
              peerID != 0,
              let affineMatrix = coordinateTransforms.affineMatrixs[peerID]
        else {
            print("🧭 [座標共有][失敗] 準備完了になりましたが、相手Peerまたは変換行列を取得できません。otherPeer=\(peerID), matrixKeys=\(coordinateTransforms.affineMatrixs.keys.sorted())")
            return
        }

        print("🧭 [座標共有][変換完成] otherPeer=\(peerID), affineMatrix=\(affineMatrix)")
        if isHosting {
            // RealityView がホスト空間に検証マーカーを生成し、次の配置配信で送る。
            gameManager?.requestCoordinateValidationMarker()
            print("🧭 [配置同期][送信開始] 配置担当端末が変換済み配置を全端末へ送ります")
            sendAuthoritativePlacement(to: .all)
            return
        }

        print("🧭 [配置同期][受信要求] 配置担当端末のスナップショットを要求します")
        // 両端末の「設定を完了する」を押す時刻には差があるため、短時間だけ再試行する。
        joinExistingHost()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            self?.joinExistingHost()
            try? await Task.sleep(for: .milliseconds(800))
            self?.joinExistingHost()
        }
    }

    /// Kit の「設定を完了しました」で session.state が initial に戻ったことを記録する。
    /// resetPeer() は affineMatrixs を保持するため、以後も保存済み変換行列で配置同期できる。
    func coordinateSharingPreparationDidClose() {
        let matrixPeerIDs = gameCoordinateTransforms?.affineMatrixs.keys.sorted() ?? []
        print("🧭 [座標共有][UIを閉じた] 標準UIは initial に戻りました。保持済み変換行列のPeer=\(matrixPeerIDs)")
    }

    /// 標準UIの段階遷移をそのまま出力し、指合わせで止まった場所を特定できるようにする。
    func coordinateSharingStateDidChange(from oldState: String, to newState: String) {
        print("🧭 [座標共有][UI状態] \(oldState) → \(newState)")
        if oldState == "prepared" && newState == "initial" {
            coordinateSharingPreparationDidClose()
        }
        if newState == "prepared" {
            // SwiftUI の状態変更通知中に配置用 RPC を送ると、さらに別の状態変更が
            // 同期的に入る。次の MainActor ターンへ送って状態変更の再入を避ける。
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.coordinateSharingDidPrepare()
            }
        }
        // 6点目を受け取ると両端末が confirm になる。座標共有の開始側だけが
        // 計算・保存を実行するため、片側の「設定を完了する」押し忘れをなくせる。
        if newState == "confirm" {
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.finishCoordinateSharing()
            }
        }
    }

    private var coordinateOtherPeerID: Int? {
        guard let rpcModel else { return nil }
        let session = gameCoordinateTransforms?.session
        guard session?.isOtherPeerInitialized == true else { return nil }
        let peerID = session?.otherPeerId ?? 0
        return rpcModel.mcPeerIDUUIDWrapper.standby.contains(where: { $0.hash == peerID })
            ? peerID
            : nil
    }

    private weak var gameCoordinateTransforms: CoordinateTransforms?

    func attach(coordinateTransforms: CoordinateTransforms) {
        gameCoordinateTransforms = coordinateTransforms
    }

    /// Aさんが微調整・オクルージョン配置を確定するたびに呼ぶ。
    /// 相手との指合わせ完了後なら、相手座標系へ変換して直ちに反映する。
    func updateAuthoritativePlacement(_ placement: AhaPlacementSnapshot) {
        // Aさんが単独で配置した後、ゲームホストを選ぶケースに備え、
        // 接続前でもこの端末の候補配置を保持しておく。
        authoritativePlacement = placement
        print("🧭 [配置同期][正本を保存] objects=\(placement.objects.coordinateLog), boxes=\(placement.occlusionBoxes.count), marker=\(placement.coordinateValidationMarker.coordinateLog), isPlacementOwner=\(isHosting)")
        guard isHosting else {
            print("🧭 [配置同期][送信待機] この端末は配置担当ではありません")
            return
        }
        guard hasUsableCoordinateTransform else {
            print("🧭 [配置同期][送信待機] 座標変換行列がまだ完成していません")
            return
        }
        sendAuthoritativePlacement(to: .all)
    }

    private func sendAuthoritativePlacement(to target: RPCUnicastMultiTarget) {
        guard isHosting else {
            print("🧭 [配置同期][送信中止] この端末は配置担当ではありません")
            return
        }
        guard let rpcModel else {
            print("🧭 [配置同期][送信中止] RPCモデルがありません")
            return
        }
        guard let authoritativePlacement else {
            print("🧭 [配置同期][送信中止] 送信する確定配置がまだありません")
            return
        }
        guard hasUsableCoordinateTransform else {
            print("🧭 [配置同期][送信中止] 変換行列が未完成、または接続相手の行列がありません")
            return
        }

        let peers = rpcModel.mcPeerIDUUIDWrapper.standby.map(\.hash)
        print("🧭 [配置同期][送信] target=\(String(describing: target)), peers=\(peers), objects=\(authoritativePlacement.objects.coordinateLog), boxes=\(authoritativePlacement.occlusionBoxes.count), marker=\(authoritativePlacement.coordinateValidationMarker.coordinateLog)")
        let results = rpcModel.run(
            transforming: target,
            AhaGameEntity.self,
            .applyPlacement(authoritativePlacement)
        )
        print("🧭 [配置同期][送信結果] \(results)")
    }

    /// 変換UIを閉じた後も affineMatrixs は残る。状態ではなく、接続中Peer向けの行列の有無を判定する。
    private var hasUsableCoordinateTransform: Bool {
        guard let rpcModel, let coordinateTransforms = gameCoordinateTransforms else { return false }
        let connectedPeerIDs = rpcModel.mcPeerIDUUIDWrapper.standby.map(\.hash)
        return !connectedPeerIDs.isEmpty
            && connectedPeerIDs.allSatisfy { coordinateTransforms.affineMatrixs[$0] != nil }
    }

    /// この端末をゲーム進行のホストにする。複数端末で同時に押さず、1台だけで実行する。
    func becomeHost() {
        guard let gameManager, let rpcModel else { return }
        let hostID = rpcModel.mcPeerIDUUIDWrapper.mine.hash
        let targetID = gameManager.prepareMultiplayerRound()
        publish(AhaRoundSnapshot(
            hostPeerID: hostID,
            roundID: UUID(),
            targetID: targetID,
            phase: .setup
        ))
    }

    /// 既存ホストへ現在のスナップショットを要求する。
    func joinExistingHost() {
        guard let rpcModel else {
            print("🧭 [配置同期][受信要求中止] RPCモデルがありません")
            return
        }
        print("🧭 [配置同期][スナップショット要求] localPeer=\(rpcModel.mcPeerIDUUIDWrapper.mine.hash), 接続中Peer=\(rpcModel.mcPeerIDUUIDWrapper.standby.map(\.hash))")
        let request = AhaGameEntity.request(
            .requestSnapshot(AhaPeerRequest(peerID: rpcModel.mcPeerIDUUIDWrapper.mine.hash)),
            to: 0
        )
        _ = rpcModel.run(remoteOnly: request, toEach: .all)
    }

    func requestStartRound() {
        guard let rpcModel else { return }
        if hostPeerID == nil {
            // 単独実行や最初の端末では、その端末をホストとして開始する。
            becomeHost()
        }
        if isHosting {
            startRoundAsHost()
        } else if let hostPeerID {
            _ = rpcModel.run(remoteOnly: AhaGameEntity.request(
                .requestStart(AhaPeerRequest(peerID: rpcModel.mcPeerIDUUIDWrapper.mine.hash)),
                to: hostPeerID
            ))
        }
    }

    /// ローカルの指差し結果をホストへ送り、ホストだけが正解を確定する。
    func submitAnswer(modelID: String) {
        guard let rpcModel else { return }
        if isHosting {
            completeRoundAsHost(answeredModelID: modelID)
        } else if let hostPeerID {
            _ = rpcModel.run(remoteOnly: AhaGameEntity.request(
                .submitAnswer(AhaAnswerRequest(
                    peerID: rpcModel.mcPeerIDUUIDWrapper.mine.hash,
                    modelID: modelID
                )),
                to: hostPeerID
            ))
        }
    }

    func requestReplay() {
        guard let rpcModel else { return }
        if isHosting {
            createNextRoundAsHost()
        } else if let hostPeerID {
            _ = rpcModel.run(remoteOnly: AhaGameEntity.request(
                .requestReplay(AhaPeerRequest(peerID: rpcModel.mcPeerIDUUIDWrapper.mine.hash)),
                to: hostPeerID
            ))
        }
    }

    private func startRoundAsHost() {
        guard let snapshot = latestSnapshot,
              snapshot.phase == .setup,
              let gameManager else { return }

        // 配置開始時は正解をまだ選ばない。ゲーム開始時にホストだけが
        // obj1 → obj2 → obj3 → obj1... の順で選び、全端末へ配信する。
        let targetID = gameManager.prepareMultiplayerRound()
        publish(AhaRoundSnapshot(
            hostPeerID: snapshot.hostPeerID,
            roundID: snapshot.roundID,
            targetID: targetID,
            phase: .running
        ))
    }

    private func completeRoundAsHost(answeredModelID: String) {
        guard let snapshot = latestSnapshot,
              snapshot.phase == .running,
              snapshot.targetID == answeredModelID else { return }
        publish(AhaRoundSnapshot(
            hostPeerID: snapshot.hostPeerID,
            roundID: snapshot.roundID,
            targetID: snapshot.targetID,
            phase: .completed
        ))
    }

    private func createNextRoundAsHost() {
        guard let gameManager, let rpcModel else { return }
        let targetID = gameManager.prepareMultiplayerRound()
        publish(AhaRoundSnapshot(
            hostPeerID: rpcModel.mcPeerIDUUIDWrapper.mine.hash,
            roundID: UUID(),
            targetID: targetID,
            phase: .setup
        ))
    }

    private func publish(_ snapshot: AhaRoundSnapshot) {
        guard let rpcModel else { return }

        print("🧭 [ゲーム同期][状態配信] phase=\(snapshot.phase.rawValue), target=\(snapshot.targetID), coordinator=\(snapshot.hostPeerID), peers=\(rpcModel.mcPeerIDUUIDWrapper.standby.map(\.hash))")

        // 接続相手がまだいない状態で MCSession.send(_:toPeers:) を呼ぶと
        // "Invalid peerIDs parameter" になる。先にローカルだけを確定し、
        // 後から接続した端末には joinExistingHost() の応答で配信する。
        _ = apply(snapshot: snapshot)
        guard !rpcModel.mcPeerIDUUIDWrapper.standby.isEmpty else { return }
        _ = rpcModel.run(syncAll: AhaGameEntity.request(.applySnapshot(snapshot)))
    }

    fileprivate func apply(snapshot: AhaRoundSnapshot) -> RPCResult {
        hostPeerID = snapshot.hostPeerID
        latestSnapshot = snapshot
        gameManager?.applyMultiplayerSnapshot(snapshot)
        print("🧭 [ゲーム同期][状態を適用] phase=\(snapshot.phase.rawValue), target=\(snapshot.targetID), coordinator=\(snapshot.hostPeerID), localIsCoordinator=\(isHosting)")
        return .success(())
    }

    fileprivate func respondToSnapshotRequest(_ request: AhaPeerRequest) -> RPCResult {
        guard isHosting, let rpcModel, let latestSnapshot else {
            print("🧭 [配置同期][要求を無視] 配置担当またはゲーム状態が未確定です")
            return .success(())
        }
        print("🧭 [配置同期][要求を受信] requester=\(request.peerID)。ゲーム状態と確定配置を返します")
        let result = rpcModel.run(remoteOnly: AhaGameEntity.request(
            .deliverSnapshot(latestSnapshot),
            to: request.peerID
        ))
        // 既に座標共有済みの再参加者なら、配置も同時に復元する。
        sendAuthoritativePlacement(to: .peer(request.peerID))
        return result
    }

    fileprivate func handleStartRequest(_ request: AhaPeerRequest) -> RPCResult {
        guard isHosting else { return .success(()) }
        startRoundAsHost()
        return .success(())
    }

    fileprivate func handleAnswerRequest(_ request: AhaAnswerRequest) -> RPCResult {
        guard isHosting else { return .success(()) }
        completeRoundAsHost(answeredModelID: request.modelID)
        return .success(())
    }

    fileprivate func handleReplayRequest(_ request: AhaPeerRequest) -> RPCResult {
        guard isHosting else { return .success(()) }
        createNextRoundAsHost()
        return .success(())
    }

    fileprivate func applyPlacement(_ placement: AhaPlacementSnapshot) -> RPCResult {
        // transforming は送信元でもローカル実行される。ホストの正本は上書きしない。
        guard !isHosting else {
            print("🧭 [配置同期][自端末への適用を省略] 配置担当の正本を維持します")
            return .success(())
        }
        print("🧭 [配置同期][受信・適用] objects=\(placement.objects.coordinateLog), boxes=\(placement.occlusionBoxes.count), marker=\(placement.coordinateValidationMarker.coordinateLog)")
        gameManager?.applySharedPlacement(placement)
        return .success(())
    }
}

private extension Array where Element == AhaObjectPlacement {
    var coordinateLog: String {
        map { placement in
            let p = placement.matrix.simdMatrix.columns.3
            return "\(placement.objectID)=(\(p.x), \(p.y), \(p.z))"
        }
        .joined(separator: ", ")
    }
}

private extension Optional where Wrapped == AhaTransformMatrix {
    var coordinateLog: String {
        guard let matrix = self else { return "none" }
        let p = matrix.simdMatrix.columns.3
        return "(\(p.x), \(p.y), \(p.z))"
    }
}

/// ImmersiveRPCKitへ登録する、アハ体験専用の型安全なRPC定義。
@available(visionOS 26.0, *)
struct AhaGameEntity: RPCEntity {
    static let codingKey = "ahaGameEntity"

    enum BroadcastMethod: RPCBroadcastMethod {
        typealias Handler = MultiplayerGameSession
        case applySnapshot(AhaRoundSnapshot)

        func execute(on handler: MultiplayerGameSession) -> RPCResult {
            switch self {
            case .applySnapshot(let snapshot):
                return handler.apply(snapshot: snapshot)
            }
        }
    }
    //TransformalUnicastMethodを実装して　アフィン行列を適用すれば実装できるかも
    enum UnicastMethod: RPCTransformableUnicastMethod {
        typealias Handler = MultiplayerGameSession
        case requestSnapshot(AhaPeerRequest)
        case deliverSnapshot(AhaRoundSnapshot)
        case requestStart(AhaPeerRequest)
        case submitAnswer(AhaAnswerRequest)
        case requestReplay(AhaPeerRequest)
        case applyPlacement(AhaPlacementSnapshot)

        func execute(on handler: MultiplayerGameSession) -> RPCResult {
            switch self {
            case .requestSnapshot(let request):
                return handler.respondToSnapshotRequest(request)
            case .deliverSnapshot(let snapshot):
                return handler.apply(snapshot: snapshot)
            case .requestStart(let request):
                return handler.handleStartRequest(request)
            case .submitAnswer(let request):
                return handler.handleAnswerRequest(request)
            case .requestReplay(let request):
                return handler.handleReplayRequest(request)
            case .applyPlacement(let placement):
                return handler.applyPlacement(placement)
            }
        }

        /// ホスト空間の行列を、送信先ごとのARワールド座標へ変換する。
        func applying(affineMatrix: simd_float4x4) -> Self {
            switch self {
            case .applyPlacement(let placement):
                let objects = placement.objects.map {
                    AhaObjectPlacement(
                        objectID: $0.objectID,
                        matrix: affineMatrix * $0.matrix.simdMatrix
                    )
                }
                let boxes = placement.occlusionBoxes.map {
                    AhaOcclusionBoxPlacement(
                        id: $0.id,
                        matrix: affineMatrix * $0.matrix.simdMatrix
                    )
                }
                let marker = placement.coordinateValidationMarker.map {
                    affineMatrix * $0.simdMatrix
                }
                return .applyPlacement(.init(
                    objects: objects,
                    occlusionBoxes: boxes,
                    coordinateValidationMarker: marker
                ))
            default:
                return self
            }
        }
    }
}
