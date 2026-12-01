//
//  ContentView.swift
//  aha-moment
//
//  Created by k24052kk on 2026/07/31.
//

import SwiftUI
import RealityKit
import RealityKitContent
import ImmersiveRPCKit

struct ContentView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(GameManager.self) private var gameManager

    var body: some View {
        VStack(spacing: 20) {
            Text("Aha Moment")
                .font(.largeTitle)

            ToggleImmersiveSpaceButton()

            Divider()

            Text("共同プレイの準備")
                .font(.title2)
            Text("先に実物へ配置する人は、下のボタンを押してから Immersive Space で配置を完了してください。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("この端末で実物に合わせて配置する") {
                appModel.multiplayerGame.beginPlacement()
            }
            .disabled(appModel.multiplayerGame.hasPlacementOwner)

            Divider()

            Text("2人で座標を合わせる")
                .font(.title2)
            Text("配置担当端末が接続済みの相手1台を選んで開始します。相手側での選択操作や完了ボタン操作は不要です。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            // 座標計算・型安全なRPCはImmersiveRPCKitを利用し、開始と完了だけを
            // アプリ側で一元管理して、両端末の初期化漏れを防ぐ。
            CoordinatedCoordinateSharingView()
        }
        .padding()
        .onAppear {
            appModel.multiplayerGame.attach(gameManager: gameManager, rpcModel: appModel.rpcModel)
        }
        // PreparationState は Equatable ではないため、表示名を使って全段階を監視する。
        // これにより、座標共有がどの画面・段階で止まったかをログで追跡できる。
        .onChange(of: String(describing: appModel.coordinateTransforms.session.state)) { oldState, newState in
            appModel.multiplayerGame.coordinateSharingStateDidChange(
                from: oldState,
                to: newState
            )
        }
    }
}

#Preview(windowStyle: .automatic) {
    ContentView()
        .environment(AppModel())
}
