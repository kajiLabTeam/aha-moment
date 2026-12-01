//
//  CoordinatedCoordinateSharingView.swift
//  aha-moment
//
//  アプリ側で進行を一元管理しつつ、座標計算と通信は ImmersiveRPCKit に委ねる画面。
//

import ImmersiveRPCKit
import MultipeerConnectivity
import SwiftUI

struct CoordinatedCoordinateSharingView: View {
    @Environment(AppModel.self) private var appModel

    private var session: CoordinateTransforms.CoordinateSession {
        appModel.coordinateTransforms.session
    }

    private var connectedPeers: [MCPeerID] {
        appModel.rpcModel.mcPeerIDUUIDWrapper.standby
    }

    var body: some View {
        VStack(spacing: 14) {
            Text("2人で座標を合わせる")
                .font(.title2)

            switch session.state {
            case .initial:
                initialContent
            case .selecting:
                Text("座標共有の開始準備中です…")
            case .getTransformMatrixHost:
                hostCaptureContent
            case .getTransformMatrixClient:
                clientCaptureContent
            case .confirm:
                confirmContent
            case .prepared:
                preparedContent
            }

            if let error = appModel.multiplayerGame.coordinateSharingError {
                Text(error)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                Button("座標共有をやり直す") {
                    appModel.multiplayerGame.resetCoordinateSharing()
                }
            }
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder
    private var initialContent: some View {
        if appModel.multiplayerGame.isHosting {
            if connectedPeers.count == 1, let peer = connectedPeers.first {
                Text("接続中の相手: \(peer.displayName)")
                    .foregroundStyle(.secondary)
                Text("開始後は、表示された側だけが各回の開始ボタンを押します。もう一方は指を合わせるだけです。")
                    .foregroundStyle(.secondary)
                Button("この相手と座標共有を開始") {
                    appModel.multiplayerGame.beginCoordinateSharing(with: peer.hash)
                }
            } else if connectedPeers.isEmpty {
                Text("相手端末の接続を待っています。接続済みになってから開始してください。")
                    .foregroundStyle(.secondary)
            } else {
                Text("座標共有は2人専用です。接続中の端末を1台だけにしてください。")
                    .foregroundStyle(.red)
            }
        } else {
            Text("配置担当端末が座標共有を開始するのを待っています。こちらで相手を選ぶ必要はありません。")
                .foregroundStyle(.secondary)
        }
    }

    private var hostCaptureContent: some View {
        VStack(spacing: 12) {
            Text("右手の人差し指を合わせる \(session.matrixCount + 1) / \(session.matrixCountLimit)")
                .font(.title3)
            Text("2人の指先を合わせて静止してから、開始を押してください。約3秒後に自動取得します。")
                .foregroundStyle(.secondary)
            Button("\(session.matrixCount + 1)回目 開始") {
                appModel.multiplayerGame.captureCoordinateSample()
            }
            .disabled(session.requestedTransform)
            if session.requestedTransform {
                ProgressView("位置を取得中です…")
            }
        }
    }

    private var clientCaptureContent: some View {
        VStack(spacing: 12) {
            Text("右手の人差し指を合わせる \(min(session.matrixCount + 1, session.matrixCountLimit)) / \(session.matrixCountLimit)")
                .font(.title3)
            Text("相手端末が開始を押したら、右手の人差し指を合わせて静止してください。")
                .foregroundStyle(.secondary)
            if session.requestedTransform {
                ProgressView("位置を取得中です…")
            } else {
                Text("相手の開始を待っています")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var confirmContent: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("6点の座標を検証して、配置を同期しています…")
                .foregroundStyle(.secondary)
        }
    }

    private var preparedContent: some View {
        VStack(spacing: 12) {
            Text("座標共有が完了しました")
                .font(.title3)
            Text("配置担当端末のオブジェクト位置を、相手端末へ自動同期しました。")
                .foregroundStyle(.secondary)
        }
    }
}
