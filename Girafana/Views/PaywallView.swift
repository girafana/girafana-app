import SwiftUI

struct PaywallView: View {
    let highlightedFeature: ProFeature?

    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPlan: ProProductID = .lifetime
    @State private var showingPrivacySheet = false
    @State private var statusBanner: String?
    @State private var isSubmittingPurchase = false

    init(highlightedFeature: ProFeature? = nil) {
        self.highlightedFeature = highlightedFeature
    }

    private let orderedPlans: [ProProductID] = [.lifetime, .annual]

    private var isPurchaseInFlight: Bool {
        isSubmittingPurchase || purchases.isPurchasing
    }

    private var isBusy: Bool {
        isPurchaseInFlight || purchases.isRestoring
    }

    var body: some View {
        content
            .onAppear {
                if !isBusy {
                    purchases.errorMessage = nil
                }
            }
            .task {
                await purchases.loadProducts()
            }
            .interactiveDismissDisabled(isPurchaseInFlight)
    }

    #if os(tvOS)
    /// Apple TV has the whole screen and is read from the sofa: what Pro adds on the left, the
    /// plans and the buttons on the right, nothing to scroll. The Menu button closes it.
    private var content: some View {
        HStack(alignment: .center, spacing: GirafanaTVSpacing.xxxl) {
            VStack(alignment: .leading, spacing: GirafanaTVSpacing.xl) {
                tvHeaderSection
                tvFeatureGrid
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: GirafanaTVSpacing.l) {
                if let highlightedFeature {
                    highlightedCallout(highlightedFeature)
                }
                planPickerSection
                ctaSection
                legalFooterSection
            }
            .frame(width: 680)
            .focusSection()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.girafanaGroupedBackground.ignoresSafeArea())
        .onExitCommand {
            if !isPurchaseInFlight { dismiss() }
        }
        .fullScreenCover(isPresented: $showingPrivacySheet) {
            PrivacyPromiseSheet()
        }
    }

    private var tvHeaderSection: some View {
        HStack(alignment: .center, spacing: GirafanaTVSpacing.xl) {
            Image("GiraffeMascot")
                .resizable()
                .scaledToFill()
                .frame(width: 130, height: 130)
                .clipShape(.girafanaIcon(size: 130))
                .shadow(color: Color.accentColor.opacity(0.25), radius: 24, y: 10)

            VStack(alignment: .leading, spacing: GirafanaTVSpacing.sm) {
                HStack(spacing: GirafanaTVSpacing.s) {
                    Text("Girafana Pro")
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    Text("UNIVERSAL")
                        .font(.system(.caption2, design: .rounded, weight: .bold))
                        .padding(.horizontal, GirafanaTVSpacing.s)
                        .padding(.vertical, GirafanaTVSpacing.xs)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.primary)
                }

                Text("One purchase covers iPhone, iPad, Mac, Apple TV, and widgets. Built for self-hosted Grafana OSS with zero cloud middleman.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var tvFeatureGrid: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: GirafanaTVSpacing.xl, alignment: .topLeading),
                GridItem(.flexible(), alignment: .topLeading)
            ],
            alignment: .leading,
            spacing: GirafanaTVSpacing.m
        ) {
            ForEach(ProFeature.allCases) { feature in
                HStack(alignment: .top, spacing: GirafanaTVSpacing.s) {
                    Image(systemName: feature.systemImage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 40)
                    VStack(alignment: .leading, spacing: GirafanaTVSpacing.xxs) {
                        Text(feature.title)
                            .font(.caption.weight(.semibold))
                        Text(feature.summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    #else
    private var content: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: GirafanaSpacing.sectionGap) {
                    headerSection

                    if let highlightedFeature {
                        highlightedCallout(highlightedFeature)
                    }

                    featureListSection

                    planPickerSection

                    ctaSection

                    legalFooterSection
                }
                .frame(maxWidth: GirafanaSpacing.readableWidth)
                .girafanaPageMargins()
                .padding(.vertical, GirafanaSpacing.l)
                .frame(maxWidth: .infinity)
            }
            .background(Color.girafanaGroupedBackground)
            .girafanaScreen("Girafana Pro")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .disabled(isPurchaseInFlight)
                }
            }
            .sheet(isPresented: $showingPrivacySheet) {
                PrivacyPromiseSheet()
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 680)
        #endif
    }
    #endif

    private var headerSection: some View {
        VStack(spacing: GirafanaSpacing.m) {
            Image("GiraffeMascot")
                .resizable()
                .scaledToFill()
                .frame(width: 74, height: 74)
                .clipShape(.girafanaIcon(size: 74))
                .shadow(color: Color.accentColor.opacity(0.25), radius: 14, y: 6)

            VStack(spacing: GirafanaSpacing.xs) {
                HStack(spacing: GirafanaSpacing.xs) {
                    Text("Girafana Pro")
                        .font(.system(.title, design: .rounded, weight: .bold))
                    Text("UNIVERSAL")
                        .font(.system(.caption2, design: .rounded, weight: .bold))
                        .girafanaPillPadding()
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        // Primary text: accent text on its own light tint is under 4.5:1.
                        .foregroundStyle(Color.primary)
                }

                Text("One purchase covers iPhone, iPad, Mac, Apple TV, and widgets. Built for self-hosted Grafana OSS with zero cloud middleman.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, GirafanaSpacing.xxs)
    }

    private func highlightedCallout(_ feature: ProFeature) -> some View {
        HStack(alignment: .top, spacing: GirafanaSpacing.m) {
            Image(systemName: feature.systemImage)
                .font(.headline)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.14), in: .girafanaTile)

            VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                Text(feature.title)
                    .font(.subheadline.weight(.semibold))
                Text(feature.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(GirafanaSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaCard(tint: .accentColor)
    }

    private static let featureIconSize: CGFloat = 24

    private var featureListSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(ProFeature.allCases.enumerated()), id: \.element.id) { idx, feature in
                HStack(alignment: .top, spacing: GirafanaSpacing.m) {
                    Image(systemName: feature.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: Self.featureIconSize, height: Self.featureIconSize)
                    VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                        Text(feature.title)
                            .font(.subheadline.weight(.semibold))
                        Text(feature.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .girafanaCardRowPadding()

                if idx < ProFeature.allCases.count - 1 {
                    Divider().padding(.leading, GirafanaSpacing.cardPadding + Self.featureIconSize + GirafanaSpacing.m)
                }
            }
        }
        .girafanaCard()
    }

    /// On Apple TV the plan in focus lifts, so the rows need room between them.
    private static var planSpacing: CGFloat {
        #if os(tvOS)
        GirafanaTVSpacing.m
        #else
        GirafanaSpacing.m
        #endif
    }

    private var planPickerSection: some View {
        VStack(spacing: Self.planSpacing) {
            ForEach(orderedPlans) { plan in
                let isSelected = (selectedPlan == plan)
                Button {
                    selectedPlan = plan
                    purchases.errorMessage = nil
                } label: {
                    HStack(spacing: GirafanaSpacing.m) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

                        VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                            HStack(spacing: GirafanaSpacing.xs) {
                                Text(plan.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if let badge = plan.badge {
                                    Text(badge)
                                        .font(.caption2.weight(.bold))
                                        .girafanaPillPadding(.small)
                                        .background(
                                            (plan == .lifetime ? Color.accentColor : SemanticColor.green.swiftUIColor).opacity(0.16),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(Color.primary)
                                }
                            }
                            Text(plan.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 6)

                        VStack(alignment: .trailing, spacing: GirafanaSpacing.xxxs) {
                            Text(purchases.displayPrice(for: plan))
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(.primary)
                            Text(plan.periodSuffix)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .girafanaCardRowPadding()
                    .girafanaCard()
                    .overlay(
                        RoundedRectangle.girafanaCard
                            .strokeBorder(
                                isSelected ? Color.accentColor : Color.secondary.opacity(0.18),
                                lineWidth: isSelected ? 2 : 1
                            )
                    )
                }
                .paywallPlanButtonStyle()
                .disabled(isBusy)
                .opacity(isBusy && !isSelected ? 0.6 : 1.0)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private var ctaSection: some View {
        VStack(spacing: GirafanaSpacing.m) {
            if let message = purchases.errorMessage ?? statusBanner {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(purchases.errorMessage != nil ? .red : SemanticColor.green.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, GirafanaSpacing.s)
            }

            if purchases.isPro {
                HStack(spacing: GirafanaSpacing.s) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(SemanticColor.green.swiftUIColor)
                    Text("Active: \(purchases.entitlement.statusSummary)")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, GirafanaSpacing.l)
                .girafanaCard(tint: SemanticColor.green.swiftUIColor)
            } else {
                Button {
                    guard !isBusy else { return }
                    isSubmittingPurchase = true
                    statusBanner = nil
                    Task {
                        defer { isSubmittingPurchase = false }
                        await handlePurchase()
                    }
                } label: {
                    HStack(spacing: GirafanaSpacing.s) {
                        if isPurchaseInFlight {
                            GirafanaSpinner(size: 14, lineWidth: 2, tint: .white)
                            Text("Processing…")
                                .fontWeight(.semibold)
                        } else {
                            Text(ctaTitle)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, GirafanaSpacing.xxs)
                }
                .buttonStyle(.borderedProminent)
                .girafanaAccentFill()
                .controlSize(.large)
                .disabled(isBusy)
                .allowsHitTesting(!isBusy)
            }

            Button {
                Task {
                    let restored = await purchases.restorePurchases()
                    if restored {
                        statusBanner = "Girafana Pro restored!"
                    }
                }
            } label: {
                if purchases.isRestoring {
                    GirafanaSpinner(size: 14, lineWidth: 2)
                } else {
                    Text("Restore Purchases")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .paywallTextButtonStyle()
            .disabled(isBusy)
            .padding(.top, GirafanaSpacing.xxxs)
        }
    }

    private var ctaTitle: String {
        let price = purchases.displayPrice(for: selectedPlan)
        switch selectedPlan {
        case .lifetime:
            return "Unlock Lifetime · \(price)"
        case .annual:
            return "Start 7-Day Free Trial · \(price)/yr"
        }
    }

    private var legalFooterSection: some View {
        VStack(spacing: GirafanaSpacing.s) {
            Text(
                selectedPlan == .lifetime
                    ? "One-time Apple App Store purchase shared across your iPhone, iPad, and Mac via your Apple Account. Family Sharing supported."
                    : "Subscriptions renew automatically unless canceled at least 24 hours before the end of the current period. Manage or cancel anytime in your Apple Account Settings."
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            HStack(spacing: GirafanaSpacing.l) {
                Button("Privacy Promise") {
                    showingPrivacySheet = true
                }
                .paywallTextButtonStyle()

                Text("·").foregroundStyle(.tertiary)

                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .padding(.top, GirafanaSpacing.xxxs)
    }

    private func handlePurchase() async {
        statusBanner = nil
        let outcome = await purchases.purchase(selectedPlan)
        if outcome == .purchased {
            dismiss()
        }
    }
}

private extension View {
    /// A plan row. The remote needs to show which one has focus, which the plain style doesn't.
    @ViewBuilder
    func paywallPlanButtonStyle() -> some View {
        #if os(tvOS)
        buttonStyle(.card)
        #else
        buttonStyle(.plain)
        #endif
    }

    /// A text-only button, except on Apple TV, where it keeps the platter that shows focus.
    @ViewBuilder
    func paywallTextButtonStyle() -> some View {
        #if os(tvOS)
        self
        #else
        buttonStyle(.plain)
        #endif
    }
}

// MARK: - In-App Privacy Promise & Non-Affiliation Sheet

struct PrivacyPromiseSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Zero Telemetry, Zero Cloud Middleman") {
                    privacyRow(
                        icon: "network",
                        title: "Direct Connections Only",
                        detail: "Girafana communicates solely with the Grafana server URLs you configure—over LAN, Tailscale, WireGuard, or HTTPS."
                    )
                    privacyRow(
                        icon: "key.fill",
                        title: "Apple Keychain & Optional iCloud Sync",
                        detail: "Service Account tokens, Basic Auth passwords, and custom reverse-proxy headers are stored in Apple Keychain. When iCloud Sync is enabled, secrets sync exclusively via end-to-end encrypted Apple iCloud Keychain and connections via your private iCloud container—never through third-party servers."
                    )
                    privacyRow(
                        icon: "eye.slash.fill",
                        title: "No Analytics or Tracking",
                        detail: "Girafana contains zero third-party analytics, crash-reporting SDKs, or advertising identifiers."
                    )
                    privacyRow(
                        icon: "creditcard.fill",
                        title: "App Store Billing",
                        detail: "Pro purchases are processed privately by Apple StoreKit. Girafana never sees your payment details."
                    )
                }

                Section("Trademark & Independence") {
                    Text("Girafana is an independent client for Grafana® OSS. Not affiliated with, endorsed by, or sponsored by Grafana Labs. Grafana® is a registered trademark of Raintank, Inc. d/b/a Grafana Labs.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Link(destination: URL(string: "https://girafana.app/privacy")!) {
                        Label("Online Privacy Policy (girafana.app)", systemImage: "safari")
                    }
                }
            }
            .girafanaScreen("Privacy & Legal")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }

    private func privacyRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: GirafanaSpacing.m) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
                .padding(.top, GirafanaSpacing.xxxs)
            VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, GirafanaSpacing.xxxs)
    }
}
