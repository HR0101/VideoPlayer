import SwiftUI

struct SettingsView: View {
    var isEmbeddedInTab = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var manager: ServerConnectionViewModel
    @EnvironmentObject private var browser: ServerBrowser
    @EnvironmentObject private var nav: AppNavigationState
    @State private var health: Health?
    private struct Health: Decodable {
      let freeDiskBytes: Int64?
      let lowDisk: Bool
      let library: String
    }

    private func refreshHealth() async {
      health = nil
      guard let address = manager.currentAddress, let url = URL(string: address + "/healthz") else { return }
      do {
        let (data, _) = try await URLSession.shared.data(for: ServerAuth.request(url, address: address))
        guard !Task.isCancelled, manager.currentAddress == address else { return }
        health = try JSONDecoder().decode(Health.self, from: data)
      } catch { if !Task.isCancelled { health = nil } }
    }

    private var serverSection: some View {
      Section {
        if let address = manager.currentAddress {
          let connected = !manager.authRequired && manager.errorMessage == nil && !manager.isLoading
          Label(connected ? "接続中" : manager.authRequired ? "認証が必要です" : "未接続", systemImage: "circle.fill")
            .foregroundStyle(connected ? ArkTheme.online : ArkTheme.caution)
          LabeledContent("接続先") { Text(address).monospacedDigit().textSelection(.enabled) }
          if let health {
            if let bytes = health.freeDiskBytes {
              LabeledContent("空き容量") {
                Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                  .monospacedDigit().foregroundStyle(health.lowDisk ? ArkTheme.caution : ArkTheme.body)
              }
            }
            LabeledContent("書き込み", value: health.library == "ready" ? "通常" : health.library == "readOnly" ? "読み取り専用" : "利用不可")
          } else { Text("サーバーの状態を取得できません").foregroundStyle(.secondary) }
          Button("Macリモコン") { nav.isShowingRemote = true }
          Button("接続解除", role: .destructive) {
            browser.manualSelection = true
            manager.updateServer(nil)
          }
        } else {
          Button("未接続・接続先を選ぶ") { nav.selectedTab = .album }
        }
      } header: { Text("サーバー接続") } footer: {
        if health?.lowDisk == true { Text("空き容量が少なくなっています．").foregroundStyle(ArkTheme.caution) }
        if health?.library == "readOnly" { Text("読み取り専用のため変更は保存できません．") }
      }
    }

    @EnvironmentObject var appSettings: AppSettings
    @State private var newExcludedWord: String = ""
    
    var body: some View {
        NavigationStack {
            Form {
                serverSection
                // 値は短く保つ（長いと行の中で途中が「…」に切れる）。補足は footer に回す。
                Section {
                    Picker("動画リストの表示", selection: $appSettings.upNextDisplayStyle) {
                        Text("自動").tag(0)
                        Text("リスト").tag(1)
                        Text("グリッド").tag(2)
                    }

                } header: { Text("表示") }
                Section {
                    Picker("画像で次へ進む", selection: $appSettings.photoTapNavigationMode) {
                        Text("右タップ").tag(0)
                        Text("左タップ").tag(1)
                    }
                    
                    Toggle("同じアルバムだけ表示", isOn: $appSettings.showSameAlbumOnlyDefault)
                        .tint(Color.appGold)
                        
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("ショートの表示サイズ")
                            Spacer()
                            Text("\(Int(appSettings.shortsVideoFillScale * 100))%")
                                .monospacedDigit()
                                .foregroundStyle(Color.appTextSecondary)
                        }
                        Slider(value: $appSettings.shortsVideoFillScale, in: 0.0...1.0)
                            .tint(Color.appGold)
                        HStack {
                            Text("横幅いっぱい").font(.caption).foregroundStyle(Color.appTextTertiary)
                            Spacer()
                            Text("縦いっぱい").font(.caption).foregroundStyle(Color.appTextTertiary)
                        }
                    }
                } header: {
                    Text("再生と操作")
                } footer: {
                    Text("動画リストの「自動」は、画面の幅に応じてリストとグリッドを切り替えます。")
                }

                Section {
                    Picker("動画アルバム", selection: $appSettings.remoteVideoAlbumSortOrder) {
                        ForEach(RemoteSortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }

                    Picker("画像アルバム", selection: $appSettings.remotePhotoAlbumSortOrder) {
                        ForEach(RemoteSortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }

                    HStack(spacing: 12) {
                        TextField("除外する文字列を追加 (例: IMG_)", text: $newExcludedWord)
                            .textFieldStyle(.plain)
                            .foregroundStyle(Color.appIcon)
                            .onSubmit {
                                addExcludedWord()
                            }
                        Button(action: addExcludedWord) {
                            Image(systemName: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.appIcon)
                                .frame(width: 30, height: 30)
                                .background(Color.appControl, in: Circle())
                                .minimumTapTarget()
                        }
                        .buttonStyle(.plain)
                        .disabled(newExcludedWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("追加")
                    }

                    ForEach(appSettings.excludedTitleWords, id: \.self) { word in
                        Text(word)
                            .foregroundStyle(Color.appIcon)
                    }
                    .onDelete { indexSet in
                        appSettings.excludedTitleWords.remove(atOffsets: indexSet)
                    }
                } header: {
                    Text("並び順と除外フィルタ")
                } footer: {
                    Text("指定した文字列が含まれる場合、タイトルから除外します。")
                }

                Section {
                    Picker("サムネイルの取得位置", selection: $appSettings.thumbnailOption) {
                        ForEach(ThumbnailOption.allCases) { option in
                            Text(option.description).tag(option)
                        }
                    }
                } header: {
                    Text("サムネイル")
                }

                Section {
                    LabeledContent("バージョン", value: appVersionText)
                } header: {
                    Text("このアプリ")
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(isEmbeddedInTab ? .large : .inline)
            .toolbar {
              if !isEmbeddedInTab { Button("完了") { dismiss() } }
            }
            .task(id: manager.currentAddress) { await refreshHealth() }
            .refreshable { await refreshHealth() }
        }
    }
    
    /// 「1.0 (12)」のような、設定画面に出すバージョン表記。
    private var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "\(version) (\(build))"
    }

    private func addExcludedWord() {
        let trimmed = newExcludedWord.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !appSettings.excludedTitleWords.contains(trimmed) {
            appSettings.excludedTitleWords.append(trimmed)
            newExcludedWord = ""
        }
    }
}
