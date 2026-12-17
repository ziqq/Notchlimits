import AppKit
import SwiftUI

struct ColumnView: View {
    let column: AccountColumn
    var isExpanded = true
    /// Повторный вход по нажатию на чип re-auth. nil — чип не нажимается.
    var onRelogin: (() -> Void)? = nil

    var body: some View {
        let period = column.windows.isEmpty ? column.stats.first { $0.key == "period" } : nil
        let stats = column.stats.filter { $0.key != period?.key }

        VStack(alignment: .leading, spacing: 0) {
            // Префикс провайдера («CLAUDE · ») всегда приглушён. Имя колонки
            // («me») подсвечиваем основным цветом ТОЛЬКО у активного аккаунта —
            // у остальных оно такое же приглушённое, как префикс.
            (Text(column.provider.displayName + " · ").foregroundColor(Theme.secondary)
                + Text(column.displayName).foregroundColor(column.isActive ? Theme.primary : Theme.secondary))
                .font(.system(size: 9.5, weight: .semibold))
                .kerning(1.3)
                .lineLimit(1)

            // Строку подзаголовка резервируем всегда — даже когда её нет.
            // Иначе колонка с почтой (Codex) уезжает вниз относительно
            // колонки без неё (Claude), и первые строки лимитов не совпадают.
            Text(column.subtitle?.isEmpty == false ? column.subtitle! : " ")
                .font(.system(size: 9))
                .foregroundColor(Theme.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.top, 2)
                .opacity(column.subtitle?.isEmpty == false ? 1 : 0)

            Spacer().frame(height: 10)

            if column.hasData {
                VStack(alignment: .leading, spacing: 10) {
                    if let period {
                        VStack(alignment: .leading, spacing: LimitRowView.lineSpacing) {
                            Text(L.t("column.usageUnavailable"))
                                .font(LimitRowView.titleFont)
                                .foregroundColor(Theme.primary)
                            Capsule().fill(Theme.track)
                                .frame(height: LimitRowView.trackHeight)
                                .accessibilityHidden(true)
                            HStack(alignment: .firstTextBaseline) {
                                Text(period.label)
                                Spacer(minLength: 4)
                                Text(period.value).monospacedDigit()
                            }
                            .font(LimitRowView.timingFont)
                            .foregroundColor(Theme.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if column.windows.isEmpty {
                        Text(L.t("column.usageUnavailable"))
                            .font(LimitRowView.titleFont)
                            .foregroundColor(Theme.tertiary)
                    }
                    ForEach(column.windows) { window in
                        LimitRowView(window: window, isExpanded: isExpanded)
                    }
                }
                if !stats.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(stats) { stat in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                // Невидимая опора шрифта заголовка окна: строка
                                // получает его высоту и базовую линию и стоит
                                // вровень с окном соседней колонки.
                                Text(" ")
                                    .font(.system(size: 11, weight: .medium))
                                    .frame(width: 0)
                                    .hidden()
                                Text(stat.label)
                                    .font(.system(size: 9.5))
                                    .foregroundColor(Theme.tertiary)
                                    .lineLimit(1)
                                Spacer(minLength: 10)
                                Text(stat.value)
                                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                    .foregroundColor(Theme.secondary)
                                    .fixedSize()
                            }
                        }
                    }
                    // Тот же шаг, что между окнами: строка на уровне следующего
                    // окна соседних колонок.
                    .padding(.top, 10)
                }

                // Причину, по которой данные замерли, показываем прямо над
                // возрастом: иначе протухший токен выглядит просто как старые
                // цифры, и непонятно, что надо перелогиниться.
                if case .reauth(let message) = column.status {
                    ReauthChip(title: message, action: onRelogin)
                        .padding(.top, 8)
                } else if let problem = Self.problem(for: column.status) {
                    Text(problem.message)
                        .font(.system(size: 9.5))
                        .foregroundColor(problem.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                }
                if let updatedAt = staleUpdatedAt {
                    TimelineView(.periodic(from: .now, by: isExpanded ? 1 : 600)) { context in
                        Text(L.t("column.stale", Format.age(updatedAt, now: context.date)))
                            .font(.system(size: 9))
                            .foregroundColor(Theme.tertiary)
                    }
                    .padding(.top, Self.problem(for: column.status) == nil ? 8 : 2)
                }
            } else {
                PlaceholderView(status: column.status, onRelogin: onRelogin)
            }

        }
    }

    /// Сообщение о проблеме, которую видно даже поверх кэша.
    /// 429 сюда не попадает — это ожидание, а не поломка.
    static func problem(for status: ColumnStatus) -> (message: String, color: Color)? {
        switch status {
        case .reauth(let message): return (message, Theme.yellow.opacity(0.9))
        case .failed(let message): return (message, Theme.red.opacity(0.9))
        case .unavailable: return (L.t("column.usageUnavailable"), Theme.tertiary)
        case .paused: return (L.t("column.pollingPaused"), Theme.tertiary)
        case .ok, .loading, .waiting: return nil
        }
    }

    /// Серая пометка о возрасте данных: показываем, когда свежего ответа нет.
    private var staleUpdatedAt: Date? {
        guard let updatedAt = column.updatedAt else { return nil }
        switch column.status {
        case .ok where !column.fromCache:
            return nil
        default:
            return updatedAt
        }
    }
}

private struct PlaceholderView: View {
    let status: ColumnStatus
    let onRelogin: (() -> Void)?

    var body: some View {
        if case .reauth(let message) = status {
            ReauthChip(title: message, action: onRelogin)
        } else if status == .ok {
            Text(L.t("column.usageUnavailable"))
                .font(.system(size: 10.5))
                .foregroundColor(Theme.tertiary)
        } else if let problem = ColumnView.problem(for: status) {
            Text(problem.message)
                .font(.system(size: 10.5))
                .foregroundColor(problem.color)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                    .frame(width: 12, height: 12)
                Text(L.t("column.updating"))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.tertiary)
            }
        }
    }
}

/// Маленький жёлтый чип «re-auth»: по нажатию открывается Terminal со
/// входом в этот аккаунт. Подложка и рамка — чтобы было видно, что это
/// кнопка, а не просто надпись; размер — как у мелкого текста колонки.
private struct ReauthChip: View {
    let title: String
    let action: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        Button { action?() } label: {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .lineLimit(1)
            .foregroundColor(Theme.yellow.opacity(hovering ? 1 : 0.9))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Theme.yellow.opacity(hovering ? 0.24 : 0.13)))
            .overlay(Capsule().strokeBorder(Theme.yellow.opacity(hovering ? 0.55 : 0.32), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .fixedSize()
        .onHover { inside in
            // pop — только в пару к своему push, чужой курсор не снимаем.
            if inside, action != nil, !hovering {
                hovering = true
                NSCursor.pointingHand.push()
            } else if !inside, hovering {
                hovering = false
                NSCursor.pop()
            }
        }
        .help(L.t("column.reauth.help"))
    }
}

struct LimitRowView: View {
    static let titleFont = Font.system(size: 11, weight: .medium)
    static let timingFont = Font.system(size: 9.5)
    static let lineSpacing: CGFloat = 4
    static let trackHeight: CGFloat = 5

    let window: LimitWindow
    var isExpanded = true

    private var fraction: Double { min(max(window.utilization / 100, 0), 1) }
    private var color: Color { Theme.color(for: window.utilization) }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.lineSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // Названия вроде «GPT-5.3-Codex-Spark · Недельное окно» длиннее
                // колонки, поэтому переносим их, а не режем многоточием.
                Text(window.title)
                    .font(Self.titleFont)
                    .foregroundColor(Theme.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(Format.percent(window.utilization))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundColor(color)
                    .fixedSize()
                    // Проценты не сжимаем: переносится заголовок.
                    .layoutPriority(1)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.track)
                    Capsule()
                        .fill(color)
                        .frame(width: max(fraction > 0 ? 3 : 0, proxy.size.width * fraction))
                }
            }
            .frame(height: Self.trackHeight)

            // Время сброса видно всегда. Если при текущем темпе упрёмся в предел
            // раньше сброса — дописываем прогноз к той же строке тревожным цветом
            // (совсем скоро — красным). Точная дата предела — в тултипе.
            if let resetsAt = window.resetsAt {
                // Дата прогноза неизменна между опросами: не создаём форматтер на каждом тике.
                let forecastTime = window.exhaustsAt.map(Format.clock)
                TimelineView(.periodic(from: .now, by: isExpanded ? 1 : 600)) { context in
                    timingLine(resetsAt: resetsAt, forecastTime: forecastTime, now: context.date)
                        .font(Self.timingFont)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                // Окно ещё не началось (0 %, даты сброса нет). Держим место под
                // строку, иначе всё ниже съезжает относительно соседних колонок.
                Text(" ")
                    .font(Self.timingFont)
                    .hidden()
            }
        }
        // При наведении — точный момент сброса: «сегодня, 13:30».
        .help(window.resetsAt.map(Format.resetAbsolute) ?? "")
    }

    /// Строка тайминга: «Сброс через 2 ч 23 мин» плюс, если есть прогноз,
    /// «· предел ≈ 19:40» тем же размером, но тревожным цветом.
    private func timingLine(resetsAt: Date, forecastTime: String?, now: Date) -> Text {
        let reset = Text(Format.reset(resetsAt, now: now)).foregroundColor(Theme.tertiary)
        guard let exhaustsAt = window.exhaustsAt, let forecastTime else { return reset }
        let soon = exhaustsAt.timeIntervalSince(now) < 45 * 60
        // Отличаем только цветом — начертание и размер как у строки сброса.
        let forecast = Text("  ·  " + L.t("burn.limitAt", forecastTime))
            .foregroundColor(soon ? Theme.red : Theme.yellow)
        return reset + forecast
    }
}
