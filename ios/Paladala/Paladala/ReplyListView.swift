import SwiftUI

struct ReplyListView: View {
    let video: BiliVideo
    let rootComment: BiliComment
    let repository: PaladalaRepository

    @StateObject private var model: ReplyListViewModel
    @State private var newReplyText = ""
    @State private var isSubmitting = false

    init(video: BiliVideo, rootComment: BiliComment, repository: PaladalaRepository) {
        self.video = video
        self.rootComment = rootComment
        self.repository = repository
        _model = StateObject(wrappedValue: ReplyListViewModel(video: video, rootComment: rootComment))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m) {
                commentCard(rootComment)

                Text("全部回覆 (\(model.totalCount))")
                    .font(PaladalaTheme.FontRole.sectionHeader)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, PaladalaTheme.Spacing.s)

                if let error = model.errorMessage {
                    ErrorBanner(message: error)
                }

                if model.isLoading && model.replies.isEmpty {
                    ProgressView("載入回覆…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, PaladalaTheme.Spacing.section)
                } else if model.replies.isEmpty && model.errorMessage == nil {
                    ContentUnavailableView(
                        L10n.replies.empty,
                        systemImage: "bubble.left",
                        description: Text(L10n.replies.emptyHint)
                    )
                } else {
                    ForEach(model.replies) { reply in
                        commentCard(reply)
                            .onAppear {
                                if model.replies.isNearEnd(reply, within: 5) {
                                    Task { await model.loadMore(repository: repository) }
                                }
                            }
                    }
                }

                if model.isLoadingMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, PaladalaTheme.Spacing.section)
                }
            }
            .paladalaGlassGroup()
            .padding(PaladalaTheme.Spacing.content)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            replyComposer
                .padding(.horizontal, PaladalaTheme.Spacing.content)
                .padding(.vertical, PaladalaTheme.Spacing.s)
        }
        .paladalaBackdrop()
        .navigationTitle("回覆詳情")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.load(repository: repository)
        }
    }

    private func commentCard(_ comment: BiliComment) -> some View {
        DiscussionCommentContent(comment: comment, openReplies: nil, like: {
            Haptics.tap()
            Task {
                await model.performCommentAction(repository: repository, rpid: comment.id, actionType: "like")
            }
        }) {
            EmptyView()
        }
        .padding(PaladalaTheme.Spacing.m)
        .paladalaCardSurface(.liquidGlass)
    }

    private var replyComposer: some View {
        HStack(alignment: .bottom, spacing: PaladalaTheme.Spacing.s) {
            TextField("發表你的回覆…", text: $newReplyText, axis: .vertical)
                .font(PaladalaTheme.FontRole.bodySmall)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .padding(.horizontal, PaladalaTheme.Spacing.content)
                .padding(.vertical, PaladalaTheme.Spacing.s)
                .frame(minHeight: 44)
                .paladalaGlassSurface(in: Capsule())
                .disabled(isSubmitting)

            Button {
                isSubmitting = true
                Task {
                    if await model.submitReply(repository: repository, message: newReplyText) {
                        newReplyText = ""
                        Haptics.success()
                    } else {
                        Haptics.error()
                    }
                    isSubmitting = false
                }
            } label: {
                Group {
                    if isSubmitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.semibold))
                    }
                }
                .frame(minWidth: 28, minHeight: 32)
            }
            .paladalaButton(prominent: true)
            .accessibilityLabel(isSubmitting ? "正在送出回覆" : "送出回覆")
            .disabled(newReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
        }
        .paladalaGlassGroup()
    }
}

/// The video discussion uses flat rows and the reply thread supplies its own card surface.
struct DiscussionCommentContent<Preview: View>: View {
    let comment: BiliComment
    let openReplies: (() -> Void)?
    let like: () -> Void
    @ViewBuilder let preview: () -> Preview

    var body: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
            HStack(spacing: PaladalaTheme.Spacing.s) {
                ResilientImage(url: comment.avatarURL, maximumPixelSize: 144,
                               placeholderInitial: String(comment.authorName.prefix(1)))
                    .frame(width: 36, height: 36)
                    .clipShape(Circle())
                    .accessibilityHidden(true)

                HStack(spacing: PaladalaTheme.Spacing.xs) {
                    Text(comment.authorName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let badge = comment.vipBadge, badge.isActive {
                        VipBadgeView(badge: badge, size: .small)
                    }
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: like) {
                    Label(comment.likeCount.compactCount, systemImage: "hand.thumbsup")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .accessibilityLabel("讚好")
                .accessibilityValue(Text(comment.likeCount.formatted()))
            }

            if let openReplies {
                Button(action: openReplies) {
                    messageContent
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                messageContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var messageContent: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m) {
            Text(comment.message)
                .font(PaladalaTheme.FontRole.bodySmall)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
            preview()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
