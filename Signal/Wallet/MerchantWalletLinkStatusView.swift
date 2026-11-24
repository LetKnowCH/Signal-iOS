// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// Displays the last locally confirmed Wallet Directory link state.
/// This is not a live server-side link lookup, and signing out does not unlink the wallet.
struct MerchantWalletLinkStatusView: View {
    @ObservedObject var model: MerchantWalletModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("LetKnow connection")
                .font(.headline)

            if model.linking {
                ProgressView("Verifying wallet connection…")
            } else if model.session?.stagingLinkVerified == true {
                Label("Previously verified on this device", systemImage: "checkmark.shield")
                    .font(.subheadline)
                Text("Your wallet was linked to this LetKnow account in a previous verification.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if model.session != nil {
                Label("Not verified on this device", systemImage: "link")
                    .font(.subheadline)

                Text("Link your wallet so contacts who know your Signal ACI can find it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("Link my wallet") {
                    Task { await model.load(linkWallet: true) }
                }
                .buttonStyle(.borderedProminent)
                .tint(WalletStyle.purple)
                .disabled(model.busy || model.restoring || model.offline || model.sessionExpired || model.uncertain)

                if !model.linkStatus.isEmpty {
                    Text(model.linkStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Sign in to your wallet to manage the LetKnow connection.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Text("Signing out of Wallet does not remove the server-side connection.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}
