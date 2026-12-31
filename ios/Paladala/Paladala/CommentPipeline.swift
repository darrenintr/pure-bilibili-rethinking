// CommentPipeline.swift
//
// Single place that owns the comments fetch flow.
//
// Why this exists:
//
// Before the refactor, `BilibiliAPIClient.commentsPage(...)` was a single
// 100+ line function that fanned out across three upstream endpoints
// (legacy pn, appkey+sign, WBI sign) with two cursor shapes (Int pn and
// opaque `pagination_str`) interleaved. The endpoint choice was wired
// into control flow, the silent-gate retry was a nested closure, and
// each path re-implemented the same dedup/merge logic.
//
// The new pipeline mirrors the layout used by the open-source Flutter
// Bilibili client `guozhigq/pilipala` (their `reply/index.dart` flow):
// a single typed cursor, a chain of swappable endpoints, and a single
// decode helper that all three endpoints share. The ViewModel /
// Repository no longer know which endpoint spoke back — they only see
// `CommentPage` + `CommentCursor`.
//
// File layout:
//   1. `CommentCursor`            — sum type for the page cursor
//   2. `CommentEndpoint` protocol — one method, one result, swappable
//   3. `LegacyPnEndpoint`         — `/x/v2/reply` (pn-based, anonymous-friendly)
//   4. `AppSignedEndpoint`        — `/x/v2/reply` (appkey+sign+access_key)
//   5. `WbiSignedEndpoint`        — `/x/v2/reply/wbi/main` (silent-gate aware)
//   6. `AnonymousMainEndpoint`    — `/x/v2/reply/main` (PiliNara anonymous shape)
//   7. `CommentRepository`        — orchestrator that walks the chain
//   8. DTO / decode helpers       — shared by all four endpoints

import Foundation

// MARK: - 1. CommentCursor
//
// Bilibili serves the comment list with two incompatible cursor shapes:
//
//   • Legacy `/x/v2/reply` accepts an integer `pn` page number and
//     returns a flat `page.{count, acount, num}` block. The cursor is
//     purely local — `pn + 1`.
//
//   • App / WBI endpoints require a JSON `pagination_str` blob
//     (`{"offset":"<opaque>"}`) and return the next cursor inside
//     `data.cursor.pagination_reply.next_offset`. The cursor is opaque —
//     the server decides what it means.
//
// Mixing the two was the root cause of the original bug: a `next` cursor
// produced by the WBI path (a base64-ish token) was fed back into the
// legacy path via `Int("...")`, which silently fell back to page 1.
// Encoding the cursor as a sum type makes that bug unrepresentable —
// an endpoint that does not accept a given cursor kind returns `nil`
// and the repository walks the chain to the next endpoint that does.

enum CommentCursor: Hashable, Sendable {
    /// Legacy `/x/v2/reply` integer page number. `pn = 1` is the first page.
    case pn(Int)
    /// A signed main-list cursor must stay on the endpoint that issued it.
    case wbiOffset(String)
    /// Opaque `pagination_str` blob used by the fallback endpoints.
    /// The wrapped string is the value of `data.cursor.pagination_reply
    /// .next_offset` returned by the previous request, or empty for the
    /// first page.
    case offset(String)
    /// Sentinel for "no more pages". Set by the repository when the
    /// previous page reported `isEnd`, so the ViewModel can rely on a
    /// single `nextCommentCursor` field without a separate `hasMore` flag.
    case end

    /// Convenience start marker. The legacy pn path treats this as page 1;
    /// the app / WBI path treats it as `{"offset":""}`.
    static let start: CommentCursor = .pn(1)

    // next_offset can itself contain JSON. Interpolating it into a quoted
    // string corrupts the request as soon as the token contains a quote.
    static func paginationString(offset: String) throws -> String {
        let data = try JSONEncoder().encode(["offset": offset])
        return String(decoding: data, as: UTF8.self)
    }

    var isEnd: Bool {
        if case .end = self { return true }
        return false
    }
}

// MARK: - 2. CommentEndpoint
//
// Each endpoint owns its own request shape, sign algorithm, and decode
// path. The protocol surface is intentionally minimal so the
// `CommentRepository` orchestrator can treat them as a uniform list.
//
// `CommentCursor` is intentionally nullable: an endpoint that does not
// accept a given cursor kind (e.g. WBI receives a `.pn` cursor from a
// previous fallback fetch) returns `nil` so the repository knows to try
// the next endpoint. The orchestrator never has to inspect the cursor
// kind — it just keeps walking the chain until one returns a result.

protocol CommentEndpoint: Sendable {
    /// Fetch one page of replies.
    ///
    /// - Returns: `CommentPage` on success, `nil` when this endpoint is
    ///   not applicable to the current cursor / account state (e.g. the
    ///   app path has no `access_key`, or the cursor is from a different
    ///   endpoint family). `nil` is the orchestrator's "try the next one"
    ///   signal and is **not** an error.
    /// - Throws: real failures (network, decode, -403, etc.) so the
    ///   orchestrator can surface a typed error to the ViewModel.
    func fetchPage(aid: Int, sort: CommentSort, cursor: CommentCursor) async throws -> CommentPage?
}

// MARK: - 3. LegacyPnEndpoint
//
// The `/x/v2/reply` endpoint with bare query params (no appkey, no sign,
// no WBI). This is the only surface through which B站 currently returns
// real reply data to a third-party iOS URLSession client — the same
// path `guozhigq/pilipala` (open-source Flutter B站 client) uses.
// Verified 2026-08-02: returns the full reply list for `BV1paKb6iEny`
// (286 comments) without any appkey/sign/cookie, while the appkey+sign
// path returns `replies: null` and the WBI sign path returns `-403
// 访问权限不足`. SESSDATA is still auto-attached by `get(...)` when
// available; the path also works anonymously for first-page reads.
//
// Only accepts `.pn` cursors. If the caller passes a `.offset` cursor
// (from a previous WBI fetch), this endpoint returns `nil` so the
// repository walks the chain to the WBI endpoint that does accept it.

struct LegacyPnEndpoint: CommentEndpoint {
    let apiClient: BilibiliAPIClient
    let pageSize: Int

    init(apiClient: BilibiliAPIClient, pageSize: Int = 20) {
        self.apiClient = apiClient
        self.pageSize = pageSize
    }

    func fetchPage(aid: Int, sort: CommentSort, cursor: CommentCursor) async throws -> CommentPage? {
        // Cursor kind guard. A .pn cursor is the only shape this endpoint
        // understands. Any other kind means the caller came from a
        // different endpoint family and we should not try to re-decode it
        // here — the orchestrator will pick the right endpoint.
        let pn: Int
        switch cursor {
        case .pn(let value):
            pn = value
        case .wbiOffset, .offset, .end:
            return nil
        }
        let queryItems: [URLQueryItem] = [
            URLQueryItem(name: "oid", value: "\(aid)"),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "pn", value: "\(pn)"),
            URLQueryItem(name: "ps", value: "\(pageSize)"),
            // `sort` is accepted at the API surface for parity with the
            // other endpoints but the upstream `sort` param is hard-coded
            // to `"2"` (newest first) — B站's binary `sort=2`/`sort=3`
            // mapping for legacy pn pagination does not line up cleanly
            // with the `mode` codes the newer `/x/v2/reply/main` endpoint
            // uses, and forcing a mode here would silently drop replies.
            URLQueryItem(name: "sort", value: "2"),
        ]
        bpLog("commentsPage(legacy): fetching aid=\(aid) pn=\(pn)")
        let payload: APIResponse<LegacyCommentPayload> = try await apiClient.get(
            baseURL: apiClient.baseURL,
            path: "/x/v2/reply",
            queryItems: queryItems,
            signWithWBI: false
        )
        try payload.requireOK()
        guard let value = payload.value else {
            return CommentPage(items: [], next: nil, isEnd: true, totalCount: 0)
        }
        let totalCount = value.page?.count ?? 0
        bpLog("commentsPage(legacy): HTTP success code=\(payload.code ?? -1) page.count=\(totalCount) replies=\(value.replies?.items.count ?? 0)")
        let merged = Self.mergeReplies(
            pinned: value.topReplies?.items ?? [],
            regular: value.replies?.items ?? []
        )
        // pn-based pagination: next page is pn+1; treat as end when
        // this page returned fewer than `ps` items, when the server
        // reports `acount <= pn * ps`, or when we already have
        // `acount` worth of replies rendered.
        let acount = value.page?.acount ?? totalCount
        let reachedTotal = acount > 0 && merged.count >= acount
        let shortPage = merged.count < pageSize
        let isEnd = shortPage || reachedTotal
        let nextCursor: CommentCursor? = isEnd ? nil : .pn(pn + 1)
        return CommentPage(
            items: merged,
            next: nextCursor,
            isEnd: isEnd,
            totalCount: totalCount
        )
    }

    /// Shared dedup helper. The legacy payload has only one pinned slot
    /// (`top_replies`), so the merge is simpler than the WBI payload —
    /// but the same `Set<Int>` dedup strategy is used so the result
    /// matches what the WBI path returns for the same upstream.
    static func mergeReplies(pinned: [CommentDTO], regular: [CommentDTO]) -> [BiliComment] {
        var seen = Set<Int>()
        var merged: [BiliComment] = []
        for dto in pinned + regular {
            let model = dto.model
            if seen.insert(model.id).inserted {
                merged.append(model)
            }
        }
        return merged
    }
}

// MARK: - 4. AppSignedEndpoint
//
// `/x/v2/reply` with `appkey + sign + access_key`. The same shape the
// official B站 iOS app uses. Requires a valid `access_key` issued by
// the app QR login flow.
//
// On the current B站 back-end the TV-paired appkey is classified as a
// TV client and the comments endpoint silently returns `replies: null`
// even on videos with thousands of comments. The endpoint is preserved
// for forward compatibility in case B站 reopens the surface for
// non-mobile-classified apps.

struct AppSignedEndpoint: CommentEndpoint {
    let apiClient: BilibiliAPIClient
    /// `access_key` from the active account. When `nil` this endpoint
    /// is a no-op — the repository walks the chain to the WBI endpoint.
    let accessKeyProvider: @Sendable () async -> String?

    init(apiClient: BilibiliAPIClient, accessKeyProvider: @escaping @Sendable () async -> String?) {
        self.apiClient = apiClient
        self.accessKeyProvider = accessKeyProvider
    }

    func fetchPage(aid: Int, sort: CommentSort, cursor: CommentCursor) async throws -> CommentPage? {
        let accessKey = await accessKeyProvider()
        guard let accessKey, !accessKey.isEmpty else { return nil }
        // App endpoints use the opaque `pagination_str` cursor. The
        // legacy .pn cursor is not understood here, so we skip the
        // endpoint and let the orchestrator fall back to the WBI path.
        let offset: String
        switch cursor {
        case .pn, .wbiOffset:
            return nil
        case .offset(let value):
            offset = value
        case .end:
            return nil
        }
        let paginationStr = try CommentCursor.paginationString(offset: offset)
        bpLog("commentsPage(app): fetching aid=\(aid) sort=\(sort) offset='\(offset)'")
        let appConfig = await apiClient.currentAppConfig() ?? BilibiliAPIClient.defaultConfig
        let effectiveBuvid = (appConfig.buvid3?.isEmpty == false) ? appConfig.buvid3! : apiClient.generateMobileBuvid()
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "oid", value: "\(aid)"),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "pagination_str", value: paginationStr),
            URLQueryItem(name: "plat", value: "1"),
            URLQueryItem(name: "seek_rpid", value: ""),
            URLQueryItem(name: "web_location", value: "1315875"),
            URLQueryItem(name: "mobi_app", value: "iphone"),
            URLQueryItem(name: "platform", value: "ios"),
            URLQueryItem(name: "build", value: appBuild),
            URLQueryItem(name: "appkey", value: appKey),
            URLQueryItem(name: "access_key", value: accessKey),
            URLQueryItem(name: "ts", value: "\(Int(Date().timeIntervalSince1970))"),
            URLQueryItem(name: "buvid", value: effectiveBuvid)
        ]
        if let mode = sort.apiValue {
            queryItems.append(URLQueryItem(name: "mode", value: "\(mode)"))
        }
        queryItems.append(URLQueryItem(name: "sign", value: apiClient.appSign(queryItems)))
        let payload: APIResponse<CommentPayload> = try await apiClient.get(
            baseURL: apiClient.baseURL,
            path: "/x/v2/reply",
            queryItems: queryItems,
            signWithWBI: false
        )
        try payload.requireOK()
        // Diagnostic so we can confirm the app path actually fires
        // and what shape B站 returns. Drop once the path is stable.
        bpLog("commentsPage(app): HTTP success code=\(payload.code ?? -1) message=\(payload.message ?? "?")")
        if let val = payload.value {
            let upperKeys = val.upperTop.map { "upperTop keys=\($0.values.count)" } ?? "nil"
            let topReplies = val.topReplies.map { "topReplies items=\($0.items.count)" } ?? "nil"
            let replies = val.replies.map { "replies items=\($0.items.count)" } ?? "nil"
            let cursor = val.cursor.map { c in
                "cursor allCount=\(c.allCount) isEnd=\(c.isEnd) paginationReply=\(c.paginationReply.map { "nextOffset=\($0.nextOffset)" } ?? "nil")"
            } ?? "nil"
            bpLog("commentsPage(app): payload | upper=\(upperKeys) \(topReplies) \(replies) \(cursor)")
        }
        return CommentPageDecoder.decode(payload: payload.value)
    }
}

// MARK: - 5. WbiSignedEndpoint

/// Use the active account and the server's explicit pagination state.
/// A guest can receive a real, terminal preview even on a busy video.
struct WbiSignedEndpoint: CommentEndpoint {
    let apiClient: BilibiliAPIClient

    func fetchPage(aid: Int, sort: CommentSort, cursor: CommentCursor) async throws -> CommentPage? {
        let offset: String
        switch cursor {
        case .pn(1): offset = ""
        case .wbiOffset(let value): offset = value
        default: return nil
        }
        let queryItems = [
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "oid", value: "\(aid)"),
            URLQueryItem(name: "mode", value: sort == .newest ? "2" : "3"),
            URLQueryItem(name: "pagination_str", value: try CommentCursor.paginationString(offset: offset))
        ]
        func fetch() async throws -> CommentPage {
            let response: APIResponse<CommentPayload> = try await apiClient.get(
                baseURL: apiClient.baseURL,
                path: "/x/v2/reply/wbi/main",
                queryItems: queryItems,
                signWithWBI: true
            )
            try response.requireOK()
            return CommentPageDecoder.decode(payload: response.value, makeCursor: CommentCursor.wbiOffset)
        }

        var page = try await fetch()
        if page.items.isEmpty && page.totalCount > 0 {
            await apiClient.invalidateWBISigner()
            page = try await fetch()
            if page.items.isEmpty && page.totalCount > 0 {
                throw BilibiliAPIError.missingIdentity
            }
        }
        return page
    }
}

// MARK: - 6. AnonymousMainEndpoint

/// Anonymous fallback for the initial request and its own offset stream.
struct AnonymousMainEndpoint: CommentEndpoint {
    let apiClient: BilibiliAPIClient

    func fetchPage(aid: Int, sort: CommentSort, cursor: CommentCursor) async throws -> CommentPage? {
        let offset: String
        switch cursor {
        case .offset(let value):
            offset = value
        case .pn(let value):
            guard value == 1 else { return nil }
            offset = ""
        case .wbiOffset, .end:
            return nil
        }
        let paginationStr = try CommentCursor.paginationString(offset: offset)
        // PiliNara always sends `mode`; their default
        // `sort` parameter is `1` and the wire value is
        // `sort + 2`, so the default `mode` is `3` (hot).
        // We map the same: `.hot` → 3, `.newest` → 2.
        // There's no "no `mode`" option in PiliNara's
        // anonymous shape, so unlike WbiSignedEndpoint we
        // always append it.
        let mode: Int = (sort == .newest) ? 2 : 3
        bpLog("commentsPage(anon-main): fetching aid=\(aid) sort=\(sort) mode=\(mode) offset='\(offset)'")
        let payload: APIResponse<CommentPayload>
        do {
            payload = try await apiClient.get(
                baseURL: apiClient.baseURL,
                path: "/x/v2/reply/main",
                queryItems: [
                    URLQueryItem(name: "oid", value: "\(aid)"),
                    URLQueryItem(name: "type", value: "1"),
                    URLQueryItem(name: "pagination_str", value: paginationStr),
                    URLQueryItem(name: "mode", value: "\(mode)"),
                ],
                signWithWBI: false,
                // Dump the raw response body so we can
                // confirm the server is returning real
                // content (vs another -403 envelope in a
                // different shape). The dump goes to
                // `diagLog(.playback, ...)` under
                // `comments-raw-anon-main`; the byte count
                // alone is a strong signal — a populated
                // reply list is well over 4 KB. Must come
                // before `anonymousRequest` because Swift
                // requires labeled args to follow the
                // declaration order in `get<T>`.
                dumpRawBody: true,
                dumpTag: "comments-raw-anon-main",
                // Force the PiliNara anonymous request shape:
                // drop the iOS identity headers, send an
                // empty `Cookie` (so the SESSDATA in the
                // user's cookie jar doesn't auto-classify the
                // call as "logged-in third-party client" and
                // route us to the gated branch).
                anonymousRequest: true
            )
        } catch {
            // Diagnostic pair with the "fetching" log so
            // the failure mode is visible in the diagnostic
            // export. We deliberately let the throw
            // propagate so the repository walks the chain
            // to the WBI endpoint — if `/main` rejects us
            // with -403 the WBI path (or vice versa) is
            // still worth trying on the same fetch.
            bpLog("commentsPage(anon-main): fetch threw (\(error.localizedDescription))")
            throw error
        }
        // The /main endpoint uses the same
        // `CommentPayload` shape (replies / top_replies /
        // upper.top / cursor) as /wbi/main, so the
        // `CommentPageDecoder.decode(payload:)` from the
        // WBI path works here unchanged.
        if let val = payload.value {
            let upperKeys = val.upperTop.map { "upperTop keys=\($0.values.count)" } ?? "nil"
            let topReplies = val.topReplies.map { "topReplies items=\($0.items.count)" } ?? "nil"
            let replies = val.replies.map { "replies items=\($0.items.count)" } ?? "nil"
            let cursorDesc = val.cursor.map { c in
                "cursor next=\(c.next ?? -1) allCount=\(c.allCount) isEnd=\(c.isEnd) paginationReply=\(c.paginationReply.map { "nextOffset=\($0.nextOffset)" } ?? "nil")"
            } ?? "nil"
            bpLog("commentsPage(anon-main): payload | upper=\(upperKeys) \(topReplies) \(replies) \(cursorDesc)")
        } else {
            bpLog("commentsPage(anon-main): payload | value=nil code=\(payload.code ?? -1) message=\(payload.message ?? "?")")
        }
        let result = CommentPageDecoder.decode(payload: payload.value)
        let reportedTotal = result.totalCount
        let merged = result.items
        let nextCursor: CommentCursor? = result.next
        let isEnd = result.isEnd
        bpLog("commentsPage(anon-main): merged count=\(merged.count) allCount=\(reportedTotal) isEnd=\(isEnd) nextCursor=\(nextCursor.map(String.init(describing:)) ?? "nil")")
        // We intentionally do NOT raise `missingIdentity` on
        // the same `merged.isEmpty && reportedTotal > 0`
        // pattern that `WbiSignedEndpoint` uses. The
        // `missingIdentity` UX ("请登录后查看评论") is wrong
        // for this endpoint — by design it IS the
        // not-logged-in path. If the server returned
        // 200 OK + cursor but still withheld the
        // `replies[]`, fall through to the next endpoint
        // (WBI) by returning the page as-is. The
        // orchestrator will then walk to the WBI path and
        // either succeed or surface the proper error from
        // there. This keeps the per-endpoint error policy
        // local instead of letting one endpoint's UX
        // assumption leak into the next one's behavior.
        let nextCursorOptional: CommentCursor? = (nextCursor == .end) ? nil : nextCursor
        return CommentPage(
            items: merged,
            next: nextCursorOptional,
            isEnd: isEnd,
            totalCount: reportedTotal == 0 ? merged.count : reportedTotal
        )
    }
}

// MARK: - 7. CommentRepository

actor CommentRepository {
    private let endpoints: [CommentEndpoint]

    init(endpoints: [CommentEndpoint]) {
        self.endpoints = endpoints
    }

    /// Convenience factory that wires the four endpoints in the
    /// canonical order against the given `BilibiliAPIClient`.
    static func defaultChain(apiClient: BilibiliAPIClient) -> CommentRepository {
        // The legacy endpoint can return just three items with no cursor.
        // Prefer the signed list so a preview cannot mask a pageable result.
        let chain: [CommentEndpoint] = [
            WbiSignedEndpoint(apiClient: apiClient),
            LegacyPnEndpoint(apiClient: apiClient),
            AppSignedEndpoint(apiClient: apiClient) { [weak apiClient] in
                guard let apiClient else { return nil }
                return await apiClient.currentAppConfig()?.accessKey
            },
            AnonymousMainEndpoint(apiClient: apiClient),
        ]
        return CommentRepository(endpoints: chain)
    }

    /// Fetch one page. Walks the endpoint chain. Returns the first
    /// non-empty result. Returns an empty `CommentPage` (with
    /// `isEnd = true`) when every endpoint declined or returned empty
    /// for a video that genuinely has zero comments — the caller
    /// distinguishes the "0 comments" vs "all endpoints failed" case
    /// by the thrown error.
    func fetchPage(aid: Int, sort: CommentSort, cursor: CommentCursor) async throws -> CommentPage {
        guard !cursor.isEnd else {
            return CommentPage(items: [], next: nil, isEnd: true, totalCount: 0)
        }
        // Reset the `FailableDecodableDiag` failure
        // counter so the per-item diagnostic log
        // surfaces the first 3 wire-shape mismatches of
        // *this* fetch only. Without this, the cap is
        // consumed by earlier fetches and a fresh
        // comment-page decode drift (the v0.5.23 build
        // 323 case — see `BilibiliCommentVIPDTO`) ships
        // silently. The counter is process-global so the
        // reset must be called explicitly at the boundary
        // of every fetch.
        FailableDecodableDiag.failureCount = 0
        var lastError: Error?
        for endpoint in endpoints {
            do {
                if let page = try await endpoint.fetchPage(aid: aid, sort: sort, cursor: cursor),
                   !page.items.isEmpty {
                    return page
                }
                // nil = endpoint declined (wrong cursor kind, no
                // access_key, …). Empty array = endpoint accepted
                // but the video has no comments yet — return it
                // verbatim so the caller does not waste cycles on
                // the next endpoint.
            } catch {
                lastError = error
                bpLog("commentsPage: endpoint \(type(of: endpoint)) threw (\(error.localizedDescription)) — continuing")
            }
        }
        // All endpoints returned nil or empty. If one of them threw,
        // propagate the failure so the caller can distinguish from
        // "this video has 0 comments really".
        if let lastError {
            throw lastError
        }
        // No endpoint threw and no endpoint returned a page. Treat
        // as a no-content result.
        bpLog("commentsPage: all endpoints declined/empty — returning empty page")
        return CommentPage(items: [], next: nil, isEnd: true, totalCount: 0)
    }
}

// MARK: - 8. DTO / decode helpers
//
// Shared by all four endpoints. Living next to the endpoints means
// a cursor-shape drift in B站's response only needs to be fixed in
// one place — every endpoint already calls `CommentPageDecoder
// .decode(...)` for the WBI/App/AnonMain payload shape, and
// `LegacyPnEndpoint.mergeReplies(...)` for the legacy payload shape.

/// Mirrors `BilibiliAPIClient`'s `CommentPayload` (the WBI / app
/// shape). New WBI responses deliver pinned comments under
/// `upper.top` (a dict keyed by rpid); the legacy `top_replies` array
/// is kept for older cache hits.
struct CommentPayload: Decodable, Sendable {
    let replies: LenientCommentArray?
    let topReplies: LenientCommentArray?
    let upperTop: PinnedCommentDict?
    let cursor: CommentCursorDTO?

    enum CodingKeys: String, CodingKey {
        case replies
        case topReplies = "top_replies"
        case upper
        case cursor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        replies = try container.decodeIfPresent(LenientCommentArray.self, forKey: .replies)
        topReplies = try container.decodeIfPresent(LenientCommentArray.self, forKey: .topReplies)
        cursor = try? container.decode(CommentCursorDTO.self, forKey: .cursor)
        if let upper = try? container.nestedContainer(keyedBy: DynamicKey.self, forKey: .upper) {
            upperTop = try? upper.decode(PinnedCommentDict.self, forKey: DynamicKey("top"))
        } else {
            upperTop = nil
        }
    }
}

/// Mirrors `BilibiliAPIClient`'s `LegacyCommentPayload`. Plain
/// `/x/v2/reply` (no appkey/sign/WBI) only — this is the only shape
/// B站 currently returns real reply data through, when the request
/// lands from an iOS URLSession client. Same path
/// `guozhigq/pilipala` (open-source Flutter B站 client) uses.
struct LegacyCommentPayload: Decodable, Sendable {
    let replies: LenientCommentArray?
    let page: LegacyCommentPage?
    let topReplies: LenientCommentArray?

    enum CodingKeys: String, CodingKey {
        case replies, page
        case topReplies = "top_replies"
    }
}

struct LegacyCommentPage: Decodable, Sendable {
    let num: Int
    let size: Int
    let count: Int
    let acount: Int

    enum CodingKeys: String, CodingKey {
        case num, size, count, acount
    }
}

struct CommentCursorDTO: Decodable, Sendable {
    let next: Int?
    let isEnd: Bool
    let allCount: Int
    let paginationReply: PaginationReplyDTO?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        next = container.decodeInt(keys: ["next"])
        isEnd = container.decodeBool(keys: ["is_end"]) ?? true
        allCount = container.decodeInt(keys: ["all_count"]) ?? 0
        paginationReply = try? container.decode(PaginationReplyDTO.self, forKey: DynamicKey("pagination_reply"))
    }
}

struct PaginationReplyDTO: Decodable, Sendable {
    let nextOffset: String

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        nextOffset = container.decodeString(keys: ["next_offset"]) ?? ""
    }
}

struct PinnedCommentDict: Decodable, Sendable {
    let values: [CommentDTO]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode([String: FailableDecodable<CommentDTO>].self)
        values = raw.values.compactMap(\.value)
    }
}

struct LenientCommentArray: Decodable, Sendable {
    let items: [CommentDTO]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode([FailableDecodable<CommentDTO>].self)
        self.items = raw.compactMap(\.value)
    }
}

/// File-scope rate-limit state for `FailableDecodable`'s
/// per-item diagnostic log. Lives in a non-generic enum
/// because Swift does not allow `static var` (a stored
/// property) inside a generic struct — only computed
/// properties are allowed there. Keeping the counter
/// at file scope (instead of on the generic type) also
/// makes the "one counter for the whole process" model
/// obvious to the next reader. See the long comment on
/// the call sites (`FailableDecodable.init` and
/// `CommentRepository.fetchPage`) for the rate-limit
/// contract.
fileprivate enum FailableDecodableDiag {
    /// Mutable counter (file-scope so a `static var` is
    /// legal). Only touched on the caller of
    /// `FailableDecodable.init` (decode thread) and
    /// `FailableDecodable.resetFailureCount` (also
    /// decode thread / main actor for the comment
    /// repository) so no atomicity is needed — Swift
    /// global `var` with single-thread access is fine.
    nonisolated(unsafe) static var failureCount: Int = 0
}

struct FailableDecodable<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        do {
            self.value = try container.decode(T.self)
        } catch {
            // Drop this element and keep going.
            // Diagnostic: log the per-item decode failure
            // so a future wire-shape drift (the v0.5.23
            // diagnostic hit this when B站's `/main`
            // endpoint started returning `vip.label` as
            // an object instead of a string, dropping
            // every comment into `value=nil` silently)
            // doesn't have to be re-debugged from
            // scratch. The log line is rate-limited to
            // 3 per decoder run via the file-scope
            // counter in `FailableDecodableDiag` — a
            // 20-comment page with all-failed items
            // would otherwise spam the diagnostic with
            // 20 identical lines. The first 3 are always
            // enough to see the underlying error; the
            // cap just stops the log file from blowing
            // up.
            FailableDecodableDiag.failureCount += 1
            if FailableDecodableDiag.failureCount <= 3 {
                bpLog("FailableDecodable<\(String(describing: T.self))> dropped an element: \(error)")
            }
            self.value = nil
        }
    }
}

extension FailableDecodable: Sendable where T: Sendable {}

struct CommentDTO: Decodable, Sendable {
    let rpid: Int
    let member: Member
    let content: Content
    let like: Int
    let rcount: Int?
    let replies: LenientCommentArray?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rpid = try container.decode(Int.self, forKey: .rpid)
        member = try container.decode(Member.self, forKey: .member)
        content = try container.decode(Content.self, forKey: .content)
        like = try container.decodeIfPresent(Int.self, forKey: .like) ?? 0
        rcount = try container.decodeIfPresent(Int.self, forKey: .rcount)
        replies = try container.decodeIfPresent(LenientCommentArray.self, forKey: .replies)
    }

    enum CodingKeys: String, CodingKey {
        case rpid
        case member
        case content
        case like
        case rcount
        case replies
    }

    var model: BiliComment {
        BiliComment(
            id: rpid,
            authorName: member.uname,
            avatarURL: member.avatarURL,
            message: content.message,
            likeCount: like,
            replyCount: rcount ?? 0,
            replies: replies?.items.map(\.model) ?? [],
            vipBadge: member.vip?.badge()
        )
    }

    struct Member: Decodable {
        let uname: String
        let avatarURL: URL?
        let vip: BilibiliCommentVIPDTO?

        enum CodingKeys: String, CodingKey {
            case uname
            case avatarURL = "avatar"
            case vip
        }
    }

    /// Bilibili reply `content` shapes are not uniform. Text replies have
    /// `message`; image replies have `pictures`; at-mentions have
    /// `at_name_to_mid`; emotes have `emote`; vote replies have `vote`.
    /// We accept whichever field is present and synthesise a label for
    /// the non-text cases so the row still renders instead of failing
    /// the whole thread.
    struct Content: Decodable {
        let message: String

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DynamicKey.self)
            if let raw = try? container.decode(String.self, forKey: DynamicKey("message")) {
                message = raw.strippingHTML
            } else if container.contains(DynamicKey("pictures")) {
                message = "[圖片評論]"
            } else if container.contains(DynamicKey("vote")) {
                message = "[投票]"
            } else if container.contains(DynamicKey("emote")) {
                message = "[表情]"
            } else if container.contains(DynamicKey("at_name_to_mid")) {
                message = "[at 訊息]"
            } else {
                message = ""
            }
        }
    }
}

/// Decodes the WBI / app payload shape into a `CommentPage`. The
/// pinned-comment merge logic (legacy `top_replies` + newer
/// `upper.top`) is shared between the WBI and app endpoints — both
/// call this helper so a future pinned-comment render change only
/// needs to be fixed in one place.
enum CommentPageDecoder {
    static func decode(
        payload: CommentPayload?,
        makeCursor: (String) -> CommentCursor = CommentCursor.offset
    ) -> CommentPage {
        guard let payload else {
            return CommentPage(items: [], next: nil, isEnd: true, totalCount: 0)
        }
        // Pinned comments arrive under `top_replies` (legacy) or
        // `upper.top` (newer). Bilibili sometimes sends a thread where
        // every visible comment is pinned — without merging we'd show
        // an empty list. The latest WBI shape drops the nested
        // `data.upper.top` dict (only `data.upper.mid` remains) and
        // uses `data.top_replies` exclusively; reading either path
        // keeps the merge defensive against older cache hits.
        let pinned = payload.upperTop?.values.map(\.model) ?? []
        let legacyPinned = payload.topReplies?.items.map(\.model) ?? []
        let regular = payload.replies?.items.map(\.model) ?? []
        var seen = Set<Int>()
        var merged: [BiliComment] = []
        for model in pinned + legacyPinned + regular {
            if seen.insert(model.id).inserted {
                merged.append(model)
            }
        }
        let reportedTotal = payload.cursor?.allCount ?? 0
        let nextCursor: CommentCursor? = {
            guard let off = payload.cursor?.paginationReply?.nextOffset,
                  !off.isEmpty else { return nil }
            return makeCursor(off)
        }()
        let isEnd = payload.cursor?.isEnd ?? true
        return CommentPage(
            items: merged,
            next: nextCursor,
            isEnd: isEnd,
            totalCount: reportedTotal == 0 ? merged.count : reportedTotal
        )
    }
}
