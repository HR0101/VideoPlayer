import SwiftUI
import Darwin

struct ServerConnectingView: View {
  let title: String
  var body: some View {
    NavigationStack {
      ScrollView {
        ServerSearchStatusView().padding()
      }
      .background(ArkTheme.canvas)
      .navigationTitle(title)
    }
  }
}

struct ServerSearchStatusView: View {
  @EnvironmentObject private var browser: ServerBrowser
  @EnvironmentObject private var manager: ServerConnectionViewModel
  @EnvironmentObject private var nav: AppNavigationState
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var manual = false
  @State private var host = ""
  @State private var port = "8080"
  @State private var invalid = false

  var body: some View {
    VStack(spacing: 18) {
      Image(systemName: "wifi").font(.largeTitle).foregroundStyle(.tint)
        .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && !browser.manualSelection)
      Text(browser.manualSelection ? "サーバー未接続" : "同じ Wi-Fi 上の ArkServer を探しています")
        .font(.headline).multilineTextAlignment(.center)
      ForEach(browser.discoveredServers.filter { $0.address != nil }) { server in
        Button { connect(server) } label: {
          Label(server.name, systemImage: "desktopcomputer").minimumTapTarget()
        }
      }
      Button("もう一度探す") {
        browser.manualSelection = false
        browser.stopBrowsing()
        browser.startBrowsing()
      }.buttonStyle(.borderedProminent).controlSize(.large)
      Button("IP アドレスを手動入力") { manual = true }.buttonStyle(.bordered).controlSize(.large)
      Button("オフラインのライブラリを開く") {
        nav.isShowingShorts = false
        nav.selectedTab = .offline
      }.buttonStyle(.plain).minimumTapTarget()
    }
    .frame(maxWidth: .infinity).padding(24)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: ArkTheme.radiusXL))
    .alert("サーバーに接続", isPresented: $manual) {
      TextField("IPv4 アドレス", text: $host).keyboardType(.decimalPad)
      TextField("ポート", text: $port).keyboardType(.numberPad)
      Button("接続") {
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1, let number = UInt16(port), number > 0 else {
          invalid = true
          return
        }
        let service = NetService(domain: "local.", type: "_myvideoserver._tcp.", name: host, port: Int32(number))
        connect(DiscoveredServer(name: host, service: service, address: "http://\(host):\(number)"))
      }
      Button("キャンセル", role: .cancel) {}
    }
    .alert("IPv4 アドレスとポート番号を確認してください", isPresented: $invalid) {
      Button("入力し直す") { manual = true }
    }
  }

  private func connect(_ server: DiscoveredServer) {
    browser.manualSelection = true
    manager.updateServer(server)
  }
}

struct PINAuthSheet: View {
  @EnvironmentObject var manager: ServerConnectionViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var pin = ""
  let stepUp: Bool

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Label(stepUp ? "破壊的操作の実行に PIN が必要です（キャッシュは保持されます）" : "Mac の ArkServer に表示された PIN を入力してください",
                systemImage: stepUp ? "shield.fill" : "lock.fill")
            .foregroundStyle(stepUp ? ArkTheme.caution : ArkTheme.ink)
          SecureField("6桁のPIN", text: $pin).keyboardType(.numberPad)
          Button(stepUp ? "PINを設定して操作に戻る" : "接続") {
            if stepUp, let address = manager.currentAddress {
              ServerAuth.authorizeDeletion(pin: pin, for: address)
            } else {
              manager.submitPIN(pin)
            }
            dismiss()
          }.disabled(pin.count != 6 || !pin.allSatisfy(\.isNumber))
        } footer: {
          if stepUp { Text("戻ったら操作をもう一度実行してください．") }
        }
      }
      .navigationTitle(stepUp ? "操作の認証" : "サーバー認証")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("キャンセル") { dismiss() } }
    }.presentationDetents([.medium, .large])
  }
}
