import SwiftUI
import UIKit

enum ArkMotion {
  static let quick = Animation.easeOut(duration: 0.16)
  static let standard = Animation.easeInOut(duration: 0.24)
  static let snappy = Animation.spring(response: 0.26, dampingFraction: 0.84)
  static let smooth = Animation.spring(response: 0.36, dampingFraction: 0.86)
  static let sheet = Animation.spring(response: 0.40, dampingFraction: 0.88)
}

@MainActor
func withArkAnimation(_ animation: Animation = ArkMotion.standard, _ change: () -> Void) {
  withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : animation, change)
}

extension View {
  func arkAnimation<T: Equatable>(_ animation: Animation, value: T) -> some View {
    modifier(ArkTransition(animation: animation, value: value))
  }
}

private struct ArkTransition<T: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  let animation: Animation
  let value: T

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? nil : animation, value: value)
  }
}

extension Color {
  static let appDarkBackground = ArkTheme.canvas
  static let appDarkSurface = ArkTheme.surface
  static let appDarkElevated = ArkTheme.elevated
  static let appGold = ArkTheme.accent
  static let appIcon = ArkTheme.ink
  static let appTextSecondary = ArkTheme.body
  static let appTextTertiary = ArkTheme.muted
  static let appOnAccent = ArkTheme.onAccent
  static let appOnBlueAccent = ArkTheme.onAccent
  static let appOnDestructive = ArkTheme.onAccent
  static let appSeparator = ArkTheme.border
  static let appHeart = ArkTheme.negative
  static let appOnline = ArkTheme.online
  static let appCaution = ArkTheme.caution
  static let appSelection = ArkTheme.controlSelected
  static let appControl = ArkTheme.control
  static let appControlSelected = ArkTheme.controlSelected
}

extension ShapeStyle where Self == Color {
    /// `.foregroundStyle(.appHeart)` と書けるようにする（Color の拡張だけでは ShapeStyle の暗黙メンバにならない）。
    static var appHeart: Color { Color.appHeart }
}

// MARK: - 定数（角丸・スペーシング）
typealias AppTheme = ArkTheme

enum ArkTheme {
  static let canvas = Color(uiColor: .systemGroupedBackground)
  static let surface = Color(uiColor: .secondarySystemGroupedBackground)
  static let elevated = Color(uiColor: .tertiarySystemGroupedBackground)
  static let control = Color(uiColor: .tertiarySystemFill)
  static let controlSelected = Color(uiColor: .secondarySystemFill)
  static let separator = Color(uiColor: .separator)
  static let ink = Color(uiColor: .label)
  static let body = Color(uiColor: .secondaryLabel)
  static let muted = Color(uiColor: .secondaryLabel)
  static let subtle = Color(uiColor: .tertiaryLabel)
  static let online = Color(uiColor: .systemGreen)
  static let caution = Color(uiColor: .systemOrange)
  static let negative = Color(uiColor: .systemRed)
  static let accent = Color.accentColor
  static let onAccent = Color.white
  static let border = separator.opacity(0.45)
  static let radiusS: CGFloat = 8
  static let radiusControl: CGFloat = 10
  static let radiusSegmentOuter = radiusControl
  static let radiusM: CGFloat = 12
  static let radiusL: CGFloat = 16
  static let radiusXL: CGFloat = 22
  static let hitTarget: CGFloat = 44
  static let minimumTapTargetSize = hitTarget
  static let pressFeedbackDuration: TimeInterval = 0.16

    /// カード縁取り用の細い線（明暗の差をつけず、一様に）
    static let cardStroke = LinearGradient(
        colors: [.appSeparator, .appSeparator],
        startPoint: .top,
        endPoint: .bottom
    )

    /// サムネイル下部の文字用スクリム
    static let bottomScrim = LinearGradient(
        stops: [
            .init(color: .clear, location: 0.0),
            .init(color: .black.opacity(0.25), location: 0.55),
            .init(color: .black.opacity(0.85), location: 1.0)
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    /// プレイヤー上部の文字用スクリム
    static let topScrim = LinearGradient(
        colors: [.black.opacity(0.75), .black.opacity(0.35), .clear],
        startPoint: .top,
        endPoint: .bottom
    )
}

// MARK: - 画面共通の背景
/// 中立の単色。光や色の重ねはしない。
struct AppBackground: View {
    var body: some View {
        Color.appDarkBackground
            .ignoresSafeArea()
    }
}

// MARK: - カード
private struct GlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(Color.appDarkSurface)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(AppTheme.cardStroke, lineWidth: 0.5)
            )
            // 影は付けず、面の明るさの差だけで下地から浮かせる（平らで静かな見た目にする）。
    }
}

extension View {
    /// 平らなカード面（下地より一段明るい単色＋細い縁線）
    func glassCard(cornerRadius: CGFloat = AppTheme.radiusL) -> some View {
        modifier(GlassCardModifier(cornerRadius: cornerRadius))
    }

    /// 見た目を保ったまま，指で押せる領域を確保します．
    func minimumTapTarget() -> some View {
        frame(minWidth: AppTheme.minimumTapTargetSize, minHeight: AppTheme.minimumTapTargetSize)
            .contentShape(Rectangle())
    }
}

// MARK: - 押下アニメーション
/// カードやサムネイルを押した時に沈み込む ButtonStyle（ハプティクス付き）
struct PressableCardStyle: ButtonStyle {
    var scale: CGFloat = 0.98
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: AppTheme.pressFeedbackDuration), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { Haptics.soft() }
            }
    }
}

// MARK: - ハプティクス
enum Haptics {
    static func soft()   { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func light()  { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}

// MARK: - ボタン
/// 主要ボタン。アクセントの単色塗り。
/// Mac 版の `ProminentActionButtonStyle` から、影とグラデーションを外した平らな版。
/// 画面ごとに同じカプセル型のボタンを書き直さないよう、これに統一する。
struct AppPrimaryButtonStyle: ButtonStyle {
    var fullWidth = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isEnabled ? Color.appOnBlueAccent : Color.appTextTertiary)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: ArkTheme.hitTarget)
            .background(Capsule().fill(isEnabled ? Color.appGold : Color.appDarkElevated))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .arkAnimation(ArkMotion.quick, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { Haptics.light() }
            }
    }
}

/// 二次ボタン。面の上に置く操作部品の地（`appControl`）に、濃淡だけの文字。色は付けない。
struct AppSecondaryButtonStyle: ButtonStyle {
    var fullWidth = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isEnabled ? Color.appIcon : Color.appTextTertiary)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: ArkTheme.hitTarget)
            .background(Capsule().fill(configuration.isPressed ? Color.appControlSelected : Color.appControl))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .arkAnimation(ArkMotion.quick, value: configuration.isPressed)
    }
}

// MARK: - 状態・エラーの案内
/// 案内の種類。色は「意味のある印」にだけ使い、面や文字は常に無彩色にする。
enum NoticeTone {
    case neutral, caution, negative

    var iconColor: Color {
        switch self {
        case .neutral: return .appTextSecondary
        case .caution: return .appCaution
        case .negative: return .appHeart
        }
    }
}

/// 空・未接続・保護中などの状態を示す、平らなカード。
/// 半透明素材（デスクトップ側の色で濁る）や色付きの塗りは使わず、細い線のアイコンと文字だけで示す。
struct NoticeCard: View {
    let icon: String
    let title: String
    var message: String? = nil
    var tone: NoticeTone = .neutral
    var actionTitle: String? = nil
    var actionIcon: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(tone.iconColor)
                .padding(.bottom, 4)
            Text(title)
                .font(.headline)
                .foregroundStyle(Color.appIcon)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Color.appTextSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            if let actionTitle, let action {
                Button(action: action) {
                    if let actionIcon {
                        Label(actionTitle, systemImage: actionIcon)
                    } else {
                        Text(actionTitle)
                    }
                }
                .buttonStyle(AppPrimaryButtonStyle())
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
        .glassCard()
    }
}

/// 画面の途中に差し込む、1 行のエラー・注意の帯。赤い塗りではなく、平らなカードに小さな印だけを置く。
struct NoticeBanner: View {
    let message: String
    var tone: NoticeTone = .caution
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: tone == .negative ? "exclamationmark.circle" : "exclamationmark.triangle")
                .font(.body)
                .foregroundStyle(tone.iconColor)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Color.appIcon)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.appGold)
            }
        }
        .padding(14)
        .glassCard(cornerRadius: AppTheme.radiusM)
    }
}

// MARK: - シマー（スケルトンローディング）
private struct ShimmerModifier: ViewModifier {
    @State private var phase: CGFloat = -1.0

    func body(content: Content) -> some View {
        content
            .overlay(
                GeometryReader { proxy in
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.10), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: proxy.size.width * 0.7)
                    .offset(x: proxy.size.width * phase)
                }
                .allowsHitTesting(false)
            )
            .clipped()
            .onAppear {
                withArkAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) {
                    phase = 1.4
                }
            }
    }
}

extension View {
    /// ローディング中のプレースホルダに光の帯を走らせる
    func shimmer() -> some View {
        modifier(ShimmerModifier())
    }
}

/// スケルトン用の無地カード
struct SkeletonCard: View {
    var cornerRadius: CGFloat = AppTheme.radiusL

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.appDarkElevated)
            .shimmer()
    }
}

// MARK: - セクションヘッダー
struct SectionHeaderView: View {
    let title: String
    let icon: String
    var accessory: AnyView? = nil

    var body: some View {
        HStack(spacing: 10) {
            // 色付きのタイルで囲まず、線の細い無彩色のアイコンだけを置く。
            Image(systemName: icon)
                .font(.subheadline.weight(.regular))
                .foregroundStyle(Color.appTextSecondary)
                .frame(width: 22)

            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.appIcon)

            Spacer()

            if let accessory {
                accessory
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - 件数バッジ
/// 件数は補足情報なので、色を付けず、控えめな面に濃淡だけで示す。
/// tint を渡すと、その塗りの上に白文字で出す（色分けしたいときだけ）。
struct CountBadge: View {
    let count: Int
    var tint: LinearGradient? = nil

    var body: some View {
        Text("\(count.formatted())")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(tint == nil ? Color.appIcon : Color.appOnAccent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background {
                if let tint {
                    Capsule().fill(tint)
                } else {
                    // 写真の上でも、濃い面の上でも読めるよう、暗い半透明の地にする。
                    Capsule()
                        .fill(Color.black.opacity(0.5))
                        .overlay(Capsule().strokeBorder(Color.appSeparator, lineWidth: 0.5))
                }
            }
    }
}

// MARK: - ライブインジケータ（接続中サーバー）
struct LiveIndicator: View {
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(Color.appOnline.opacity(0.4))
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulse ? 1.6 : 0.8)
                    .opacity(pulse ? 0 : 0.8)
                Circle()
                    .fill(Color.appOnline)
                    .frame(width: 7, height: 7)
            }
            Text("オンライン")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.appTextSecondary)
        }
        .onAppear {
            withArkAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
                pulse = true
            }
        }
    }
}

// MARK: - 時間フォーマット共通化
extension TimeInterval {
    /// 65秒 → "1:05"、3725秒 → "1:02:05"
    var mediaDurationText: String {
        guard isFinite, self >= 0 else { return "0:00" }
        let total = Int(self)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}

typealias ArkEmptyStateView = NoticeCard
typealias ArkErrorBanner = NoticeBanner
