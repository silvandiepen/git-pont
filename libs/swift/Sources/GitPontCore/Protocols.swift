import Foundation

/// Capability flags advertised by a provider implementation.
public struct GitProviderCapabilities: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let publicFileRead = GitProviderCapabilities(rawValue: 1 << 0)
    public static let authenticatedFileRead = GitProviderCapabilities(rawValue: 1 << 1)
    public static let fileCommit = GitProviderCapabilities(rawValue: 1 << 2)
    public static let fileDelete = GitProviderCapabilities(rawValue: 1 << 3)
    public static let batchCommit = GitProviderCapabilities(rawValue: 1 << 4)
    public static let directoryList = GitProviderCapabilities(rawValue: 1 << 5)
    public static let branchCreate = GitProviderCapabilities(rawValue: 1 << 6)
    public static let repositoryCreate = GitProviderCapabilities(rawValue: 1 << 7)
    public static let repositoryFork = GitProviderCapabilities(rawValue: 1 << 8)
    public static let pullRequestCreate = GitProviderCapabilities(rawValue: 1 << 9)
    public static let gitCLICredentials = GitProviderCapabilities(rawValue: 1 << 10)
    public static let branchDelete = GitProviderCapabilities(rawValue: 1 << 11)
    /// Every text file of a directory in one request (`readTextFiles`).
    public static let directoryTextRead = GitProviderCapabilities(rawValue: 1 << 12)
    /// Everything under a directory, at any depth, in one request (`listTree`).
    public static let treeList = GitProviderCapabilities(rawValue: 1 << 14)
    /// The commit a branch points at, and one file's content by its blob id (`headCommit`,
    /// `readBlob`). With `listTree` at a commit, a repository can be read from one snapshot.
    public static let snapshotRead = GitProviderCapabilities(rawValue: 1 << 18)
    /// Create and delete repository webhooks.
    public static let webhooks = GitProviderCapabilities(rawValue: 1 << 13)
    /// List organisations available to the authenticated account.
    public static let organizationList = GitProviderCapabilities(rawValue: 1 << 16)
    /// List repository issues one page at a time.
    public static let issueList = GitProviderCapabilities(rawValue: 1 << 17)
}

/// Provider-specific wording for change request objects.
public enum GitChangeRequestTerm: String, Sendable, Codable {
    case pullRequest
    case mergeRequest
}

/// Provider contract for normalized repository, file, branch, fork, and PR operations.
public protocol GitProvider: Sendable {
    var kind: GitProviderKind { get }
    var displayName: String { get }
    var capabilities: GitProviderCapabilities { get }
    var changeRequestTerm: GitChangeRequestTerm { get }

    func canHandle(url: URL) -> Bool
    /// The page that shows a file (or, for an empty path, the repository at that ref) in
    /// the provider's web interface: the link a person opens in a browser.
    func webURL(for reference: GitFileReference) -> URL?
    func parse(url: URL) throws -> GitURLParseResult
    func account(instance: GitProviderInstance, credential: GitCredential) async throws -> GitAccount
    func repositories(context: GitProviderRequestContext) async throws -> GitList<GitRepository>
    /// Organisations the connected account can create repositories in, when supported.
    func organizations(context: GitProviderRequestContext) async throws -> GitList<GitOrganization>
    func repository(_ reference: GitRepositoryReference, context: GitProviderRequestContext) async throws -> GitRepository
    func branches(repository: GitRepositoryReference, context: GitProviderRequestContext) async throws -> GitList<GitBranch>
    func readFile(_ reference: GitFileReference, context: GitProviderRequestContext) async throws -> GitRemoteFile
    func listDirectory(_ reference: GitFileReference, context: GitProviderRequestContext) async throws -> GitList<GitDirectoryEntry>
    /// File name → text for the text files directly in a directory, in one round trip.
    /// Binary files and files the provider cuts off are left out; read those with `readFile`.
    func readTextFiles(inDirectory reference: GitFileReference, context: GitProviderRequestContext) async throws -> [String: String]
    /// Every file and directory under a directory, at any depth. Paths are repository paths.
    /// `truncated` is set when the provider cut the answer short.
    func listTree(_ reference: GitFileReference, context: GitProviderRequestContext) async throws -> GitList<GitDirectoryEntry>
    /// The id of the commit a branch points at now. Providers that can advertise `.snapshotRead`.
    func headCommit(repository: GitRepositoryReference, branch: String, context: GitProviderRequestContext) async throws -> String
    /// A file's bytes by blob id (`GitDirectoryEntry.id`). An id names its content for good, so
    /// the answer never changes and can be kept for as long as wanted.
    func readBlob(id: String, repository: GitRepositoryReference, context: GitProviderRequestContext) async throws -> Data
    func commitFile(_ change: GitFileChange, context: GitProviderRequestContext) async throws -> GitCommitResult
    func deleteFile(_ request: GitFileDeleteRequest, context: GitProviderRequestContext) async throws -> GitCommitResult
    /// Write and delete several files in one commit. Providers that can advertise `.batchCommit`.
    func commitFiles(_ commit: GitMultiFileCommit, context: GitProviderRequestContext) async throws -> GitCommitResult
    func createWebhook(_ request: GitWebhookRequest, context: GitProviderRequestContext) async throws -> GitWebhook
    func deleteWebhook(id: String, repository: GitRepositoryReference, context: GitProviderRequestContext) async throws
    func createBranch(_ request: GitCreateBranchRequest, context: GitProviderRequestContext) async throws -> GitBranch
    func deleteBranch(_ request: GitDeleteBranchRequest, context: GitProviderRequestContext) async throws
    func createRepository(_ request: GitCreateRepositoryRequest, context: GitProviderRequestContext) async throws -> GitRepository
    func forkRepository(_ reference: GitRepositoryReference, context: GitProviderRequestContext) async throws -> GitRepository
    func createPullRequest(_ request: GitPullRequestRequest, context: GitProviderRequestContext) async throws -> GitPullRequest
    func findPullRequest(_ query: GitPullRequestQuery, context: GitProviderRequestContext) async throws -> GitPullRequest?
    /// Commits of a ref, newest first. `truncated` is set when there is another page.
    /// Providers that can advertise `.commitHistory`.
    func commits(_ query: GitCommitHistoryQuery, context: GitProviderRequestContext) async throws -> GitList<GitCommitSummary>
    /// One commit with every file it changed and each file's patch. `.commitHistory`.
    func commit(sha: String, repository: GitRepositoryReference, context: GitProviderRequestContext) async throws -> GitCommitDetail
    /// Pull or merge requests, newest first. `truncated` is set when there is another page.
    /// Providers that can advertise `.pullRequestList`.
    func pullRequests(_ query: GitPullRequestListQuery, context: GitProviderRequestContext) async throws -> GitList<GitPullRequest>
    /// One page of repository issues. Providers that advertise .issueList implement this.
    func issues(_ query: GitIssueListQuery, context: GitProviderRequestContext) async throws -> GitIssuePage
}

public extension GitProvider {
    func issues(_ query: GitIssueListQuery, context: GitProviderRequestContext) async throws -> GitIssuePage {
        throw GitPontError.unsupportedCapability("issueList")
    }

    func organizations(context: GitProviderRequestContext) async throws -> GitList<GitOrganization> {
        throw GitPontError.unsupportedCapability("organizations")
    }
    func webURL(for reference: GitFileReference) -> URL? { nil }

    func listTree(_ reference: GitFileReference, context: GitProviderRequestContext) async throws -> GitList<GitDirectoryEntry> {
        throw GitPontError.unsupportedCapability("listTree")
    }

    func headCommit(repository: GitRepositoryReference, branch: String, context: GitProviderRequestContext) async throws -> String {
        throw GitPontError.unsupportedCapability("headCommit")
    }

    func readBlob(id: String, repository: GitRepositoryReference, context: GitProviderRequestContext) async throws -> Data {
        throw GitPontError.unsupportedCapability("readBlob")
    }

    func createWebhook(_ request: GitWebhookRequest, context: GitProviderRequestContext) async throws -> GitWebhook {
        throw GitPontError.unsupportedCapability("createWebhook")
    }

    func deleteWebhook(id: String, repository: GitRepositoryReference, context: GitProviderRequestContext) async throws {
        throw GitPontError.unsupportedCapability("deleteWebhook")
    }

    func readTextFiles(inDirectory reference: GitFileReference, context: GitProviderRequestContext) async throws -> [String: String] {
        throw GitPontError.unsupportedCapability("readTextFiles")
    }

    func commitFiles(_ commit: GitMultiFileCommit, context: GitProviderRequestContext) async throws -> GitCommitResult {
        throw GitPontError.unsupportedCapability("commitFiles")
    }

    func findPullRequest(_ query: GitPullRequestQuery, context: GitProviderRequestContext) async throws -> GitPullRequest? {
        throw GitPontError.unsupportedCapability("findPullRequest")
    }

    func commits(_ query: GitCommitHistoryQuery, context: GitProviderRequestContext) async throws -> GitList<GitCommitSummary> {
        throw GitPontError.unsupportedCapability("commits")
    }

    func commit(sha: String, repository: GitRepositoryReference, context: GitProviderRequestContext) async throws -> GitCommitDetail {
        throw GitPontError.unsupportedCapability("commit")
    }

    func pullRequests(_ query: GitPullRequestListQuery, context: GitProviderRequestContext) async throws -> GitList<GitPullRequest> {
        throw GitPontError.unsupportedCapability("pullRequests")
    }
}

/// Per-request connection and credential context resolved by the facade.
public struct GitProviderRequestContext: Sendable {
    public var connection: GitConnection?
    public var credential: GitCredential?

    public init(connection: GitConnection?, credential: GitCredential?) {
        self.connection = connection
        self.credential = credential
    }

    public var requiredConnection: GitConnection {
        get throws {
            guard let connection else {
                throw GitPontError.authenticationRequired
            }
            return connection
        }
    }

    public var requiredCredential: GitCredential {
        get throws {
            guard let credential else {
                throw GitPontError.authenticationRequired
            }
            return credential
        }
    }
}

/// Storage abstraction for provider credentials.
public protocol CredentialStore: Sendable {
    func save(_ credential: GitCredential, for connectionID: String) async throws
    func loadCredential(for connectionID: String) async throws -> GitCredential?
    func deleteCredential(for connectionID: String) async throws
}

/// Storage abstraction for provider connection metadata.
public protocol ConnectionStore: Sendable {
    func save(_ connection: GitConnection) async throws
    func connections() async throws -> [GitConnection]
    func connection(id: String) async throws -> GitConnection?
    func delete(id: String) async throws
}

/// Minimal HTTP request abstraction used by provider modules.
public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// Minimal HTTP response abstraction returned by injected clients.
public struct HTTPResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// HTTP transport abstraction used to keep provider modules testable.
public protocol HTTPClient: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// URLSession-backed HTTP client for app and opt-in live integration use.
public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .default) {
        self.session = URLSession(configuration: configuration)
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        let (data, response) = try await session.data(for: urlRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitPontError.invalidProviderResponse("Response was not HTTP")
        }

        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            guard let key = key as? String else { continue }
            headers[key] = String(describing: value)
        }

        return HTTPResponse(statusCode: httpResponse.statusCode, headers: headers, body: data)
    }
}

/// Revalidates cached GET responses with ETag. A 304 is returned as the cached body to
/// provider decoders, while the network request still benefits from the host's quota rules.
public actor ConditionalHTTPClient: HTTPClient {
    private let base: any HTTPClient
    private let capacity: Int
    private var responses: [String: HTTPResponse] = [:]
    /// Keys oldest first, so the cache stays bounded (file bodies add up on big boards).
    private var order: [String] = []

    public init(base: any HTTPClient, capacity: Int = 1_000) {
        self.base = base
        self.capacity = max(1, capacity)
    }

    /// Number of cached responses (for tests).
    public var cachedCount: Int { responses.count }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.method.uppercased() == "GET" else { return try await base.send(request) }
        let key = request.url.absoluteString
        var conditional = request
        if let etag = responses[key]?.header("ETag") { conditional.headers["If-None-Match"] = etag }
        let response = try await base.send(conditional)
        if response.statusCode == 304, let cached = responses[key] { return cached }
        if (200..<300).contains(response.statusCode), response.header("ETag") != nil { store(response, for: key) }
        return response
    }

    private func store(_ response: HTTPResponse, for key: String) {
        if responses.updateValue(response, forKey: key) != nil {
            order.removeAll { $0 == key }
        }
        order.append(key)
        while order.count > capacity {
            responses.removeValue(forKey: order.removeFirst())
        }
    }
}

/// Provider contract for OAuth start, completion, and credential refresh.
public protocol GitAuthenticationProvider: Sendable {
    func authorizationHeaders(for credential: GitCredential, authMethod: GitAuthMethod) throws -> [String: String]
    func startOAuth(_ request: GitOAuthStartRequest) async throws -> GitOAuthStartResult
    func completeOAuth(_ request: GitOAuthCompletionRequest) async throws -> GitCredential
    func refreshCredential(_ credential: GitCredential, instance: GitProviderInstance) async throws -> GitCredential
}
