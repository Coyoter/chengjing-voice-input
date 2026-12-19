import SwiftUI
import ChengjingCore

/// Live OpenRouter 3-brand recommended model picker overlay / sheet (Spec §06.5, §15.1, §15.2).
/// Preserves current focus, search query, and unconfirmed selection when live refresh completes.
struct ModelPickerSheet: View {
    @ObservedObject var controller: AppController
    let palette: ChengjingPalette

    @State private var draftModelID: String
    @State private var searchQuery: String = ""
    @State private var sortByNewest: Bool = false
    @State private var validationError: String? = nil

    init(controller: AppController, palette: ChengjingPalette) {
        self.controller = controller
        self.palette = palette
        self._draftModelID = State(initialValue: controller.settings.openRouterModel)
    }

    private var slots: [ProviderRecommendationSlot] {
        OpenRouterCatalogService.recommend(
            models: controller.catalogModels,
            now: Date(),
            sortByNewest: sortByNewest
        )
    }

    private var isCurrentSelectionOutsidePicks: Bool {
        let current = controller.settings.openRouterModel
        return !slots.contains { $0.model?.id == current }
    }

    private var isSelectedModelMissingFromLiveCatalog: Bool {
        guard let live = controller.catalogModels, !live.isEmpty else { return false }
        let current = controller.settings.openRouterModel
        return !live.contains { $0.id == current }
    }

    private var filteredCatalogModels: [OpenRouterModelEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, let all = controller.catalogModels else { return [] }
        return all
            .filter { OpenRouterCatalogService.isBasicTextEligible($0) }
            .filter { ($0.id + " " + $0.name).lowercased().contains(q) }
            .prefix(60)
            .map { $0 }
    }

    private var freshnessText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy/MM/dd HH:mm:ss"
        switch controller.catalogStatus {
        case .idle:
            return "等待更新"
        case .loading:
            return "更新中…"
        case .updated(let date):
            return "已更新 \(fmt.string(from: date))"
        case .failedUsingCache(let date, _):
            return "無法更新 · 上次 \(fmt.string(from: date))"
        case .failedOfflineSeeds:
            return "無法更新 · 顯示離線示例"
        case .rateLimited(let until, let cachedAt):
            let timeFmt = DateFormatter()
            timeFmt.dateFormat = "HH:mm:ss"
            if let cachedAt {
                return "請於 \(timeFmt.string(from: until)) 後更新 · 上次 \(fmt.string(from: cachedAt))"
            }
            return "請求受限，請於 \(timeFmt.string(from: until)) 後更新"
        }
    }

    var body: some View {
        ZStack {
            Color(srgbHex: 0x081819, opacity: 0.38)
                .ignoresSafeArea()
                .onTapGesture {
                    controller.showModelPickerSheet = false
                }

            VStack(alignment: .leading, spacing: 11) {
                // Header
                HStack {
                    Text("推薦模型")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Spacer()
                    HStack(spacing: 8) {
                        Text(freshnessText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.caption)
                            .lineLimit(1)
                        Button {
                            controller.refreshOpenRouterCatalog(force: true)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .medium))
                                Text("更新")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(palette.marine)
                        }
                        .buttonStyle(PressFadeButtonStyle())
                    }
                }

                // Sort mode + pricing units
                HStack {
                    FixedWidthSegmentedControl(
                        items: [
                            .init(id: false, title: "日常推薦"),
                            .init(id: true, title: "最新上架")
                        ],
                        selected: sortByNewest,
                        itemWidth: 86,
                        palette: palette
                    ) { newest in
                        sortByNewest = newest
                    }
                    Spacer()
                    Text("美元／百萬 tokens · 輸入／輸出")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.caption)
                }

                // Pinned current selection banner if not among the 3 picks (Spec §15.1.6)
                if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && isCurrentSelectionOutsidePicks {
                    HStack(spacing: 8) {
                        Text("使用中")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.marine)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.soft))
                        Text(controller.settings.openRouterModel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        Spacer()
                        if isSelectedModelMissingFromLiveCatalog {
                            Text("所選模型已不可用，請重新選擇")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.amber)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.paper)
                    )
                }

                // Results list: either 3 fixed brand slots or search matches
                ScrollView {
                    VStack(spacing: 5) {
                        if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ForEach(slots) { slot in
                                brandSlotRow(slot)
                            }
                        } else if !filteredCatalogModels.isEmpty {
                            ForEach(filteredCatalogModels) { model in
                                catalogModelRow(
                                    brandTitle: model.brandPrefix,
                                    model: model,
                                    subtitle: model.id
                                )
                            }
                        } else {
                            Text("沒有符合的公開模型，或可直接輸入完整的供應商／模型 ID。")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 12)
                        }
                    }
                }
                .frame(height: 179)

                // Search / custom model ID input
                TextField("搜尋文字模型或輸入完整 ID（例如 openai/gpt-5.4-mini）", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 31)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.paper)
                    )
                    .onChange(of: searchQuery) { _, _ in
                        validationError = nil
                    }
                    .accessibilityLabel("模型搜尋或自訂 ID")

                if let validationError {
                    Text(validationError)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.amber)
                } else {
                    Text("推薦依目錄時間與費率在本機計算，非官方評比；公開清單不保證個人帳號可用。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.caption)
                        .lineLimit(2)
                }

                // Footer actions
                HStack {
                    Text(draftModelID)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 300, alignment: .leading)

                    Spacer()

                    HStack(spacing: 14) {
                        Button("取消") {
                            controller.showModelPickerSheet = false
                        }
                        .buttonStyle(PressFadeButtonStyle())
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.marine)

                        PillButton(title: "使用此模型", style: .soft, palette: palette) {
                            confirmSelection()
                        }
                    }
                }
            }
            .padding(20)
            .frame(width: 546)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: Color.black.opacity(0.22), radius: 24, x: 0, y: 12)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(palette.edge, lineWidth: 0.85)
            )
        }
        .onExitCommand {
            controller.showModelPickerSheet = false
        }
    }

    @ViewBuilder
    private func brandSlotRow(_ slot: ProviderRecommendationSlot) -> some View {
        if let model = slot.model {
            catalogModelRow(
                brandTitle: slot.brand.displayName,
                model: model,
                subtitle: slot.reason
            )
        } else {
            HStack(spacing: 8) {
                Text(slot.brand.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .frame(width: 83, alignment: .leading)
                Text(slot.reason)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.caption)
                Spacer()
                Button("重試") {
                    controller.refreshOpenRouterCatalog(force: true)
                }
                .buttonStyle(PressFadeButtonStyle())
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.marine)
            }
            .padding(.horizontal, 12)
            .frame(height: 55)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.edge, lineWidth: 1)
            )
        }
    }

    private func catalogModelRow(brandTitle: String, model: OpenRouterModelEntry, subtitle: String) -> some View {
        let isSelected = (model.id == draftModelID)
        return Button {
            draftModelID = model.id
            searchQuery = ""
            validationError = nil
        } label: {
            HStack(spacing: 8) {
                Text(brandTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .frame(width: 83, alignment: .leading)

                VStack(alignment: .leading, spacing: 2) {
                    Text(model.shortName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.caption)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(palette.marine)
                    }
                    Text(model.formattedMillionPricing)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                }
                .frame(minWidth: 120, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(height: 55)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? palette.soft : palette.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? palette.marine : palette.edge, lineWidth: 1)
            )
        }
        .buttonStyle(PressFadeButtonStyle())
        .help(model.id)
    }

    private func confirmSelection() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetID: String
        if !q.isEmpty {
            if AppSettings.isValidOpenRouterModelID(q) {
                targetID = q
            } else {
                validationError = "請點選搜尋結果，或輸入完整的「供應商/模型 ID」。"
                return
            }
        } else {
            targetID = draftModelID
        }
        controller.confirmOpenRouterModel(targetID)
    }
}
