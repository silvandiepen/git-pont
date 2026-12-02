import Foundation
import Testing
import Foundation
import GitPontCore
@testable import GitPontGitHub

@Suite("GitHubProvider", .serialized)
struct GitHubProviderTests {
    @Test func primaryRateLimit403CarriesResetFromHTTPHeaders() async throws {
        let reset = String(Int(Date().addingTimeInterval(900).timeIntervalSince1970))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordedResponseURLProtocol.self]
        RecordedResponseURLProtocol.response = (403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": reset], Data())
        let provider = GitHubProvider(httpClient: URLSessionHTTPClient(configuration: configuration))
        do {
            _ = try await provider.account(instance: .github, credential: GitCredential(accessToken: "test"))
            Issue.record("Expected rate limit")
        } catch let GitPontError.rateLimited(resetAt, _) {
            #expect(resetAt != nil && abs((resetAt?.timeIntervalSince1970 ?? 0) - Double(reset)!) < 2)
        }
    }

    @Test func conditionalGetSendsETagAndUsesCachedBodyFor304() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordedResponseURLProtocol.self]
        let protocolType = RecordedResponseURLProtocol.self
        protocolType.response = (200, ["ETag": "\"board-v1\""], Data(#"{"id":1,"login":"octocat"}"#.utf8))
        let provider = GitHubProvider(httpClient: URLSessionHTTPClient(configuration: configuration))
        _ = try await provider.account(instance: .github, credential: GitCredential(accessToken: "test"))
        protocolType.response = (304, [:], Data())
        let account = try await provider.account(instance: .github, credential: GitCredential(accessToken: "test"))
        #expect(account.login == "octocat")
        #expect(protocolType.lastIfNoneMatch == "\"board-v1\"")
    }

    @Test func parsesRepositoryURL() throws {
        let provider = GitHubProvider(httpClient: MockHTTPClient())
        let result = try provider.parse(url: URL(string: "https://github.com/owner/repo.git")!)

        guard case .resolved(let reference) = result else {
            Issue.record("Expected resolved reference")
            return
        }

        #expect(reference.instance == .github)
        #expect(reference.namespace == "owner")
        #expect(reference.name == "repo")
        #expect(reference.ref == nil)
    }

    @Test func slashedBranchURLProducesAmbiguousCandidates() throws {
        let provider = GitHubProvider(httpClient: MockHTTPClient())
        let result = try provider.parse(url: URL(string: "https://github.com/owner/repo/blob/feature/foo/doc.md")!)

        guard case .ambiguous(let candidates) = result else {
            Issue.record("Expected ambiguous reference")
            return
        }

        #expect(candidates.first?.ref == "feature/foo")
        #expect(candidates.first?.path == "doc.md")
    }

    @Test func accountLoadsCurrentUser() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"id":1,"login":"octocat","name":"Mona","avatar_url":"https://example.com/avatar.png","email":"mona@example.com"}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let account = try await provider.account(
            instance: .github,
            credential: GitCredential(accessToken: "secret-token")
        )

        #expect(account.id == "1")
        #expect(account.login == "octocat")
        let requests = await client.requests
        #expect(requests.first?.url.absoluteString == "https://api.github.com/user")
        #expect(requests.first?.headers["Authorization"] == "Bearer secret-token")
    }

    @Test func issueListUsesETagAndExcludesPullRequests() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(
            statusCode: 200,
            headers: ["ETag": "W/\"issues-v1\"", "Link": "<https://api.github.com/repos/owner/repo/issues?state=all&per_page=100&page=2>; rel=\"next\""],
            body: Data(#"[{"number":7,"title":"Fix board","body":"Details","state":"open","html_url":"https://github.com/owner/repo/issues/7","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-02T00:00:00Z","labels":[{"name":"bug"}],"user":{"login":"octocat"}},{"number":8,"title":"PR","state":"open","html_url":"https://github.com/owner/repo/pull/8","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-02T00:00:00Z","labels":[],"pull_request":{"url":"https://api.github.com/repos/owner/repo/pulls/8","html_url":"https://github.com/owner/repo/pull/8","merged_at":null}}]"#.utf8)
        ), HTTPResponse(statusCode: 304)])
        let provider = GitHubProvider(httpClient: client)
        let query = GitIssueListQuery(repository: repositoryReference, state: .open)
        let page = try await provider.issues(query, context: authenticatedContext)
        let revalidated = try await provider.issues(query, context: authenticatedContext)

        #expect(page.items.count == 1)
        #expect(page.items.first?.id == "owner/repo#7")
        #expect(page.items.first?.labels == ["bug"])
        #expect(page.nextPage == 2)
        #expect(revalidated == page)
        #expect(provider.capabilities.contains(.issueList))
        let requests = await client.requests
        #expect(requests.last?.headers["If-None-Match"] == "W/\"issues-v1\"")
        #expect(requests.first?.url.path == "/repos/owner/repo/issues")
        #expect(requests.first?.url.query?.contains("state=open") == true)
    }

    @Test func issueListSurfacesPrimaryRateLimit() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(statusCode: 403, headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800000000"])])
        let provider = GitHubProvider(httpClient: client)

        do {
            _ = try await provider.issues(GitIssueListQuery(repository: repositoryReference), context: authenticatedContext)
            Issue.record("Expected a rate-limit error")
        } catch GitPontError.rateLimited(let resetAt, let retryAfter) {
            #expect(resetAt == Date(timeIntervalSince1970: 1_800_000_000))
            #expect(retryAfter == nil)
        }
    }

    @Test func oauthDeviceStartPostsDeviceCodeRequest() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"device_code":"device","user_code":"USER-CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let result = try await provider.startOAuth(GitOAuthStartRequest(
            instance: .github,
            method: .oauthDevice,
            appConfig: OAuthAppConfig(clientID: "client-id", scopes: ["repo", "read:user"])
        ))

        guard case .device(let session) = result else {
            Issue.record("Expected device session")
            return
        }
        #expect(session.deviceCode == "device")
        #expect(session.userCode == "USER-CODE")
        #expect(session.interval == 5)
        let request = await client.requests.first
        #expect(request?.method == "POST")
        #expect(request?.url.absoluteString == "https://github.com/login/device/code")
        #expect(request?.bodyString.contains("client_id=client-id") == true)
        #expect(request?.bodyString.contains("scope=repo%20read%3Auser") == true)
    }

    @Test func oauthDeviceCompletionReturnsCredential() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"access_token":"access","refresh_token":"refresh","token_type":"bearer","scope":"repo,read:user","expires_in":3600}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let credential = try await provider.completeOAuth(GitOAuthCompletionRequest(
            instance: .github,
            method: .oauthDevice,
            appConfig: OAuthAppConfig(clientID: "client-id"),
            deviceCode: "device"
        ))

        #expect(credential.accessToken == "access")
        #expect(credential.refreshToken == "refresh")
        #expect(credential.tokenType == "bearer")
        #expect(credential.scopes == ["repo", "read:user"])
        let request = await client.requests.first
        #expect(request?.url.absoluteString == "https://github.com/login/oauth/access_token")
        #expect(request?.bodyString.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code") == true)
        #expect(request?.bodyString.contains("device_code=device") == true)
    }

    @Test func oauthRefreshUsesRefreshGrantWhenCredentialHasRefreshToken() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"access_token":"new-access","token_type":"bearer","scope":"repo"}"#.utf8)
            )
        ])
        let provider = GitHubProvider(
            httpClient: client,
            oauth: OAuthAppConfig(clientID: "client-id", clientSecret: "secret", scopes: ["repo"])
        )

        let refreshed = try await provider.refreshCredential(
            GitCredential(accessToken: "old", refreshToken: "refresh", scopes: ["repo"]),
            instance: .github
        )

        #expect(refreshed.accessToken == "new-access")
        let request = await client.requests.first
        #expect(request?.bodyString.contains("grant_type=refresh_token") == true)
        #expect(request?.bodyString.contains("refresh_token=refresh") == true)
        #expect(request?.bodyString.contains("client_secret=secret") == true)
    }

    @Test func repositoriesFollowGitHubPagination() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                headers: ["Link": #"<https://api.github.com/user/repos?page=2>; rel="next""#],
                body: Data(#"[{"name":"repo-one","full_name":"owner/repo-one","private":false,"fork":false,"default_branch":"main","html_url":"https://github.com/owner/repo-one","clone_url":"https://github.com/owner/repo-one.git","permissions":{"pull":true,"push":true,"admin":false}}]"#.utf8)
            ),
            HTTPResponse(
                statusCode: 200,
                body: Data(#"[{"name":"repo-two","full_name":"owner/repo-two","private":true,"fork":false,"default_branch":"main","permissions":{"pull":true,"push":false,"admin":false}}]"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)
        let context = GitProviderRequestContext(
            connection: GitConnection(
                id: "connection",
                instance: .github,
                accountID: "1",
                accountLogin: "octocat",
                authMethod: .personalAccessToken,
                createdAt: Date(),
                updatedAt: Date()
            ),
            credential: GitCredential(accessToken: "secret-token")
        )

        let repositories = try await provider.repositories(context: context)

        #expect(repositories.items.map(\.reference.name) == ["repo-one", "repo-two"])
        #expect(repositories.items.first?.permissions.canPush == true)
        let requests = await client.requests
        #expect(requests.count == 2)
        #expect(requests[0].url.absoluteString.contains("per_page=100"))
        #expect(requests[1].url.absoluteString == "https://api.github.com/user/repos?page=2")
    }

    @Test func branchesDecodeCommitSHA() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"[{"name":"main","commit":{"sha":"abc123"},"protected":true}]"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)
        let repository = GitRepositoryReference(instance: .github, namespace: "owner", name: "repo")

        let branches = try await provider.branches(
            repository: repository,
            context: GitProviderRequestContext(connection: nil, credential: nil)
        )

        #expect(branches.items == [GitBranch(name: "main", commitSHA: "abc123", isProtected: true)])
    }

    @Test func readFileDecodesBase64Content() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: try fixtureData("GitHub/read-file.json")
            )
        ])
        let provider = GitHubProvider(httpClient: client)
        let file = try await provider.readFile(fileReference(path: "docs/hello.txt"), context: unauthenticatedContext)

        #expect(String(decoding: file.content, as: UTF8.self) == "hello")
        #expect(file.version == .blobSHA("blob-sha"))
        let request = await client.requests.first
        #expect(request?.method == "GET")
        #expect(request?.url.absoluteString == "https://api.github.com/repos/owner/repo/contents/docs/hello.txt?ref=main")
    }

    @Test func readFileOverSizeLimitThrowsFileTooLarge() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"type":"file","encoding":"base64","size":100000001,"name":"large.bin","path":"large.bin","content":"","sha":"blob-sha"}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        await #expect(throws: GitPontError.self) {
            _ = try await provider.readFile(fileReference(path: "large.bin"), context: unauthenticatedContext)
        }
    }

    @Test func listDirectoryMapsEntryTypes() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: try fixtureData("GitHub/list-directory.json")
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let list = try await provider.listDirectory(fileReference(path: "docs"), context: unauthenticatedContext)

        #expect(list.items.map(\.type) == [.file, .directory])
        #expect(list.items.map(\.path) == ["docs/a.md", "docs/nested"])
    }

    @Test func commitFileSendsShaWhenExpectedVersionExists() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"content":{"type":"file","name":"hello.txt","path":"hello.txt","sha":"new-blob"},"commit":{"sha":"commit-sha","html_url":"https://github.com/owner/repo/commit/commit-sha"}}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let result = try await provider.commitFile(
            GitFileChange(
                reference: fileReference(path: "hello.txt"),
                content: Data("hello".utf8),
                message: "Update hello",
                targetBranch: "main",
                expectedVersion: .blobSHA("old-blob")
            ),
            context: authenticatedContext
        )

        #expect(result.commitSHA == "commit-sha")
        #expect(result.newVersion == .blobSHA("new-blob"))
        let request = await client.requests.first
        #expect(request?.method == "PUT")
        let body = String(decoding: request?.body ?? Data(), as: UTF8.self)
        #expect(body.contains(#""sha":"old-blob""#))
        #expect(body.contains(#""content":"aGVsbG8=""#))
        #expect(body.contains(#""branch":"main""#))
    }

    @Test func blindCommitLooksUpTheBlobBeforeOverwriting() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"type":"file","name":"hello.txt","path":"hello.txt","sha":"old-blob","size":5,"encoding":"none","content":""}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"content":{"type":"file","name":"hello.txt","path":"hello.txt","sha":"new-blob"},"commit":{"sha":"commit-sha"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        _ = try await provider.commitFile(
            GitFileChange(reference: fileReference(path: "hello.txt"), content: Data("hello".utf8),
                          message: "Update hello", targetBranch: "main", allowBlindOverwrite: true),
            context: authenticatedContext
        )

        let requests = await client.requests
        #expect(requests.map(\.method) == ["GET", "PUT"])
        #expect(requests[0].url.absoluteString == "https://api.github.com/repos/owner/repo/contents/hello.txt?ref=main")
        #expect(requests[1].bodyString.contains(#""sha":"old-blob""#))
    }

    @Test func blindCommitCreatesAFileWhenTheLookupFindsNothing() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 404),
            HTTPResponse(statusCode: 201, body: Data(#"{"content":{"type":"file","name":"hello.txt","path":"hello.txt","sha":"new-blob"},"commit":{"sha":"commit-sha"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        _ = try await provider.commitFile(
            GitFileChange(reference: fileReference(path: "hello.txt"), content: Data("hello".utf8),
                          message: "Create hello", targetBranch: "main", allowBlindOverwrite: true),
            context: authenticatedContext
        )

        let requests = await client.requests
        #expect(requests.map(\.method) == ["GET", "PUT"])
        #expect(!requests[1].bodyString.contains(#""sha""#))
    }

    @Test func commitFileConflictIncludesReference() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 409, body: Data(#"{"message":"Conflict"}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)
        let reference = fileReference(path: "hello.txt")

        do {
            _ = try await provider.commitFile(
                GitFileChange(
                    reference: reference,
                    content: Data("hello".utf8),
                    message: "Update hello",
                    targetBranch: "main",
                    expectedVersion: .blobSHA("old-blob")
                ),
                context: authenticatedContext
            )
            Issue.record("Expected conflict")
        } catch let error as GitPontError {
            guard case .conflict(let conflict) = error else {
                Issue.record("Expected conflict, got \(error)")
                return
            }
            #expect(conflict.reference == reference)
            #expect(conflict.expectedVersion == .blobSHA("old-blob"))
        }
    }

    @Test func emptyContentCommitIsStillAWriteRequest() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"content":{"type":"file","name":"empty.txt","path":"empty.txt","sha":"new-blob"},"commit":{"sha":"commit-sha"}}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        _ = try await provider.commitFile(
            GitFileChange(
                reference: fileReference(path: "empty.txt"),
                content: Data(),
                message: "Empty file",
                targetBranch: "main",
                expectedVersion: .blobSHA("old-blob")
            ),
            context: authenticatedContext
        )

        let request = await client.requests.first
        #expect(request?.method == "PUT")
        let body = String(decoding: request?.body ?? Data(), as: UTF8.self)
        #expect(body.contains(#""content":"""#))
    }

    @Test func deleteFileRequiresBlobSHA() async throws {
        let provider = GitHubProvider(httpClient: MockHTTPClient())

        await #expect(throws: GitPontError.self) {
            try await provider.deleteFile(
                GitFileDeleteRequest(
                    reference: fileReference(path: "hello.txt"),
                    message: "Delete hello",
                    targetBranch: "main",
                    expectedVersion: .commitID("not-a-blob")
                ),
                context: authenticatedContext
            )
        }
    }

    @Test func deleteFileSendsDeletePayload() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"commit":{"sha":"delete-commit","html_url":"https://github.com/owner/repo/commit/delete-commit"}}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let result = try await provider.deleteFile(
            GitFileDeleteRequest(
                reference: fileReference(path: "hello.txt"),
                message: "Delete hello",
                targetBranch: "main",
                expectedVersion: .blobSHA("old-blob")
            ),
            context: authenticatedContext
        )

        #expect(result.commitSHA == "delete-commit")
        #expect(result.newVersion == nil)
        let request = await client.requests.first
        #expect(request?.method == "DELETE")
        let body = String(decoding: request?.body ?? Data(), as: UTF8.self)
        #expect(body.contains(#""sha":"old-blob""#))
    }

    @Test func deleteFileConflictIncludesReference() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 409, body: Data(#"{"message":"Conflict"}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)
        let reference = fileReference(path: "hello.txt")

        do {
            _ = try await provider.deleteFile(
                GitFileDeleteRequest(
                    reference: reference,
                    message: "Delete hello",
                    targetBranch: "main",
                    expectedVersion: .blobSHA("old-blob")
                ),
                context: authenticatedContext
            )
            Issue.record("Expected conflict")
        } catch let error as GitPontError {
            guard case .conflict(let conflict) = error else {
                Issue.record("Expected conflict, got \(error)")
                return
            }
            #expect(conflict.reference == reference)
            #expect(conflict.expectedVersion == .blobSHA("old-blob"))
        }
    }

    @Test func createBranchLoadsBaseRefAndPostsNewRef() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"base-sha"}}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"ref":"refs/heads/feature","object":{"sha":"base-sha"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let branch = try await provider.createBranch(
            GitCreateBranchRequest(repository: repositoryReference, name: "feature", fromRef: "main"),
            context: authenticatedContext
        )

        #expect(branch == GitBranch(name: "feature", commitSHA: "base-sha"))
        let requests = await client.requests
        #expect(requests.map(\.method) == ["GET", "POST"])
        #expect(requests[1].url.absoluteString == "https://api.github.com/repos/owner/repo/git/refs")
        #expect(String(decoding: requests[1].body ?? Data(), as: UTF8.self).contains(#""ref":"refs\/heads\/feature""#))
    }

    @Test func deleteBranchDeletesHeadRef() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 204)
        ])
        let provider = GitHubProvider(httpClient: client)

        try await provider.deleteBranch(
            GitDeleteBranchRequest(repository: repositoryReference, name: "feature/live-write"),
            context: authenticatedContext
        )

        let request = await client.requests.first
        #expect(request?.method == "DELETE")
        #expect(request?.url.absoluteString == "https://api.github.com/repos/owner/repo/git/ref/heads/feature/live-write")
    }

    @Test func createPullRequestUsesForkHead() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 201,
                body: Data(#"{"id":99,"number":7,"title":"Update","html_url":"https://github.com/owner/repo/pull/7","head":{"ref":"feature"},"base":{"ref":"main"}}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)
        let fork = GitRepositoryReference(instance: .github, namespace: "octocat", name: "repo")

        let pullRequest = try await provider.createPullRequest(
            GitPullRequestRequest(
                repository: repositoryReference,
                title: "Update",
                body: "Body",
                sourceBranch: "feature",
                sourceRepository: fork,
                targetBranch: "main",
                draft: true
            ),
            context: authenticatedContext
        )

        #expect(pullRequest.number == 7)
        let body = String(decoding: await client.requests.first?.body ?? Data(), as: UTF8.self)
        #expect(body.contains(#""head":"octocat:feature""#))
        #expect(body.contains(#""draft":true"#))
    }

    @Test func createRepositoryUsesPersonalEndpointByDefault() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 201,
                body: Data(#"{"name":"new-repo","full_name":"octocat/new-repo","private":true,"fork":false,"default_branch":"main","permissions":{"pull":true,"push":true,"admin":true}}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let repository = try await provider.createRepository(
            GitCreateRepositoryRequest(
                name: "new-repo",
                description: "Test repo",
                isPrivate: true,
                initializeWithReadme: true
            ),
            context: authenticatedContext
        )

        #expect(repository.reference.namespace == "octocat")
        let request = await client.requests.first
        #expect(request?.method == "POST")
        #expect(request?.url.absoluteString == "https://api.github.com/user/repos")
        let body = String(decoding: request?.body ?? Data(), as: UTF8.self)
        #expect(body.contains(#""auto_init":true"#))
        #expect(body.contains(#""private":true"#))
    }

    @Test func createRepositoryCanTargetAnOrganization() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 201, body: Data(#"{"name":"new-repo","full_name":"acme/new-repo","private":true,"fork":false,"default_branch":"main","permissions":{"pull":true,"push":true,"admin":true}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)
        let repository = try await provider.createRepository(
            GitCreateRepositoryRequest(name: "new-repo", namespace: "acme", isPrivate: true, initializeWithReadme: true),
            context: authenticatedContext
        )
        #expect(repository.reference.namespace == "acme")
        #expect(await client.requests.first?.url.absoluteString == "https://api.github.com/orgs/acme/repos")
    }

    @Test func listsOrganizationsFromGitHubEndpoint() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"[{"login":"acme","name":"Acme Inc.","avatar_url":"https://avatars.example/acme.png"}]"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)
        let organizations = try await provider.organizations(context: authenticatedContext)
        #expect(organizations.items.map(\.login) == ["acme"])
        #expect(organizations.items.first?.name == "Acme Inc.")
        #expect(await client.requests.first?.url.path == "/user/orgs")
    }

    @Test func facadeCommitFileResolvesCredentialContext() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"content":{"type":"file","name":"hello.txt","path":"hello.txt","sha":"new-blob"},"commit":{"sha":"commit-sha"}}"#.utf8)
            )
        ])
        let connectionStore = InMemoryConnectionStore()
        let credentialStore = InMemoryCredentialStore()
        let connection = GitConnection(
            id: "github-connection",
            instance: .github,
            accountID: "1",
            accountLogin: "octocat",
            authMethod: .personalAccessToken,
            createdAt: Date(),
            updatedAt: Date()
        )
        await connectionStore.save(connection)
        await credentialStore.save(GitCredential(accessToken: "secret-token"), for: connection.id)
        let gitPont = GitPont(
            providers: [GitHubProvider(httpClient: client)],
            connectionStore: connectionStore,
            credentialStore: credentialStore,
            httpClient: client
        )

        let result = try await gitPont.commitFile(
            fileReference(path: "hello.txt"),
            content: Data("hello".utf8),
            message: "Update hello",
            expectedVersion: .blobSHA("old-blob")
        )

        #expect(result.commitSHA == "commit-sha")
        let request = await client.requests.first
        #expect(request?.headers["Authorization"] == "Bearer secret-token")
    }

    @Test func forkRepositoryPostsForkEndpoint() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data("[]".utf8)),
            HTTPResponse(
                statusCode: 202,
                body: Data(#"{"name":"repo","full_name":"octocat/repo","private":false,"fork":true,"default_branch":"main","parent":{"name":"repo","full_name":"owner/repo","default_branch":"main"}}"#.utf8)
            ),
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"name":"repo","full_name":"octocat/repo","private":false,"fork":true,"default_branch":"main","parent":{"name":"repo","full_name":"owner/repo","default_branch":"main"}}"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let fork = try await provider.forkRepository(repositoryReference, context: authenticatedContext)

        #expect(fork.isFork)
        #expect(fork.reference.namespace == "octocat")
        let requests = await client.requests
        #expect(requests.map(\.method) == ["GET", "POST", "GET"])
        #expect(requests[0].url.absoluteString == "https://api.github.com/repos/owner/repo/forks?per_page=100")
        #expect(requests[1].url.absoluteString == "https://api.github.com/repos/owner/repo/forks")
        #expect(requests[2].url.absoluteString == "https://api.github.com/repos/octocat/repo")
    }

    @Test func forkRepositoryReusesExistingConnectedAccountFork() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                body: Data(#"[{"name":"repo","full_name":"octocat/repo","private":false,"fork":true,"default_branch":"main","parent":{"name":"repo","full_name":"owner/repo","default_branch":"main"}}]"#.utf8)
            )
        ])
        let provider = GitHubProvider(httpClient: client)

        let fork = try await provider.forkRepository(repositoryReference, context: authenticatedContext)

        #expect(fork.isFork)
        #expect(fork.reference.namespace == "octocat")
        #expect(await client.requests.count == 1)
    }

    @Test func commitFilesBuildsOneCommitOnTheBranchHead() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"head-sha"}}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"sha":"head-sha","tree":{"sha":"base-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"blob-sha"}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"new-tree"}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"new-commit","tree":{"sha":"new-tree"},"html_url":"https://github.com/owner/repo/commit/new-commit"}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"new-commit"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let result = try await provider.commitFiles(
            GitMultiFileCommit(repository: repositoryReference, branch: "main", message: "Change three files", operations: [
                .write("docs/a.md", Data("hello".utf8)),
                .write("img/pixel.bin", Data([0xFF, 0xFE, 0x00])),
                .delete("old.md")
            ]),
            context: authenticatedContext
        )

        #expect(result.commitSHA == "new-commit")
        #expect(result.webURL?.absoluteString == "https://github.com/owner/repo/commit/new-commit")
        let requests = await client.requests
        #expect(requests.map(\.method) == ["GET", "GET", "POST", "POST", "POST", "PATCH"])
        #expect(requests[0].url.absoluteString == "https://api.github.com/repos/owner/repo/git/ref/heads/main")
        #expect(requests[1].url.absoluteString == "https://api.github.com/repos/owner/repo/git/commits/head-sha")
        #expect(requests[2].url.absoluteString == "https://api.github.com/repos/owner/repo/git/blobs")
        #expect(requests[2].bodyString.contains(#""encoding":"base64""#))
        let tree = requests[3].bodyString
        #expect(tree.contains(#""base_tree":"base-tree""#))
        #expect(tree.contains(#""content":"hello""#))
        #expect(tree.contains(#""sha":"blob-sha""#))
        #expect(tree.contains(#""sha":null"#))
        #expect(requests[4].bodyString.contains(#""parents":["head-sha"]"#))
        #expect(requests[4].bodyString.contains(#""tree":"new-tree""#))
        #expect(requests[5].url.absoluteString == "https://api.github.com/repos/owner/repo/git/refs/heads/main")
        #expect(requests[5].bodyString.contains(#""force":false"#))
        #expect(requests[5].bodyString.contains(#""sha":"new-commit""#))
    }

    @Test func commitFilesReportsAConflictWhenTheBranchMoved() async throws {
        let attempt: [HTTPResponse] = [
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"head-sha"}}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"sha":"head-sha","tree":{"sha":"base-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"new-tree"}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"new-commit","tree":{"sha":"new-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 422, body: Data(#"{"message":"Update is not a fast forward"}"#.utf8))
        ]
        let client = RecordingHTTPClient(responses: attempt + attempt + attempt)
        let provider = GitHubProvider(httpClient: client)

        do {
            _ = try await provider.commitFiles(
                GitMultiFileCommit(repository: repositoryReference, branch: "main", message: "Change", operations: [.write("a.md", Data("a".utf8))]),
                context: authenticatedContext
            )
            Issue.record("Expected a conflict")
        } catch let GitPontError.providerUnavailable(message) {
            #expect(message.contains("branch kept moving"))
        }
        #expect(await client.requests.count == 15, "three failed ref updates is the retry limit")
    }

    @Test func commitFilesRebuildsOnTheNewBranchHeadAfterOneNonFastForward() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"old-head"}}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"sha":"old-head","tree":{"sha":"old-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"abandoned-tree"}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"abandoned-commit","tree":{"sha":"abandoned-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 422, body: Data(#"{"message":"Update is not a fast forward"}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"new-head"}}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"sha":"new-head","tree":{"sha":"new-base-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"new-tree"}"#.utf8)),
            HTTPResponse(statusCode: 201, body: Data(#"{"sha":"landed-commit","tree":{"sha":"new-tree"}}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/main","object":{"sha":"landed-commit"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let result = try await provider.commitFiles(
            GitMultiFileCommit(repository: repositoryReference, branch: "main", message: "Change", operations: [.write("a.md", Data("a".utf8))]),
            context: authenticatedContext
        )

        #expect(result.commitSHA == "landed-commit")
        let requests = await client.requests
        #expect(requests.count == 10)
        #expect(requests[1].url.lastPathComponent == "old-head")
        #expect(requests[6].url.lastPathComponent == "new-head")
        #expect(requests[7].bodyString.contains(#""base_tree":"new-base-tree""#))
        #expect(requests[8].bodyString.contains(#""parents":["new-head"]"#))
    }

    @Test func commitFilesRejectsTheSamePathTwice() async throws {
        let provider = GitHubProvider(httpClient: MockHTTPClient())
        await #expect(throws: GitPontError.self) {
            _ = try await provider.commitFiles(
                GitMultiFileCommit(repository: repositoryReference, branch: "main", message: "Change", operations: [.write("a.md", Data()), .delete("a.md")]),
                context: authenticatedContext
            )
        }
    }


    @Test func readFileOverOneMegabyteComesThroughTheRawMediaType() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"type":"file","name":"big.png","path":"big.png","sha":"blob-sha","size":2000000,"encoding":"none","content":""}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data([0x89, 0x50, 0x4E, 0x47]))
        ])
        let provider = GitHubProvider(httpClient: client)

        let file = try await provider.readFile(fileReference(path: "big.png"), context: authenticatedContext)

        #expect(file.content == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(file.version == .blobSHA("blob-sha"))
        let requests = await client.requests
        #expect(requests.count == 2)
        #expect(requests[1].headers["Accept"] == "application/vnd.github.raw+json")
        #expect(requests[1].url.absoluteString == "https://api.github.com/repos/owner/repo/contents/big.png?ref=main")
    }

    @Test func readTextFilesReturnsTheTextBlobsOfADirectory() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"data":{"repository":{"object":{"entries":[{"name":"a.md","type":"blob","object":{"text":"A","isTruncated":false}},{"name":"cut.md","type":"blob","object":{"text":"par","isTruncated":true}},{"name":"pic.png","type":"blob","object":{"text":null,"isTruncated":false}},{"name":"sub","type":"tree","object":{}}]}}}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let texts = try await provider.readTextFiles(inDirectory: fileReference(path: "docs"), context: authenticatedContext)

        #expect(texts == ["a.md": "A"])
        let request = await client.requests.first
        #expect(request?.url.absoluteString == "https://api.github.com/graphql")
        #expect(request?.bodyString.contains(#""expression":"main:docs""#) == true)
    }

    @Test func readTextFilesOfAMissingDirectoryIsNotFound() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"data":{"repository":{"object":null}}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        do {
            _ = try await provider.readTextFiles(inDirectory: fileReference(path: "nope"), context: authenticatedContext)
            Issue.record("Expected notFound")
        } catch GitPontError.notFound {
        }
    }


    @Test func createWebhookPostsAPushHook() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(statusCode: 201, body: Data(#"{"id":42}"#.utf8))])
        let provider = GitHubProvider(httpClient: client)

        let hook = try await provider.createWebhook(
            GitWebhookRequest(repository: repositoryReference, url: URL(string: "https://relay.example/hook/abc")!, secret: "s3cret"),
            context: authenticatedContext
        )

        #expect(hook.id == "42")
        let request = await client.requests.first
        #expect(request?.method == "POST")
        #expect(request?.url.absoluteString == "https://api.github.com/repos/owner/repo/hooks")
        #expect(request?.headers["Content-Type"] == "application/json")
        #expect(request?.bodyString.contains(#""events":["push"]"#) == true)
        #expect(request?.bodyString.contains(#""secret":"s3cret""#) == true)
        #expect(request?.bodyString.contains(#""content_type":"json""#) == true)
    }

    @Test func deleteWebhookDeletesItByID() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(statusCode: 204)])
        let provider = GitHubProvider(httpClient: client)

        try await provider.deleteWebhook(id: "42", repository: repositoryReference, context: authenticatedContext)

        let request = await client.requests.first
        #expect(request?.method == "DELETE")
        #expect(request?.url.absoluteString == "https://api.github.com/repos/owner/repo/hooks/42")
    }

    @Test func createWebhookWithoutAdminRightsIsNotFound() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(statusCode: 404)])
        let provider = GitHubProvider(httpClient: client)

        do {
            _ = try await provider.createWebhook(
                GitWebhookRequest(repository: repositoryReference, url: URL(string: "https://relay.example/hook")!),
                context: authenticatedContext
            )
            Issue.record("Expected notFound")
        } catch GitPontError.notFound {
        }
    }

    @Test func blindDeleteLooksUpTheBlobFirst() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"type":"file","name":"big.png","path":"big.png","sha":"blob-sha","size":2000000,"encoding":"none","content":""}"#.utf8)),
            HTTPResponse(statusCode: 200, body: Data(#"{"content":null,"commit":{"sha":"commit-sha"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let result = try await provider.deleteFile(
            GitFileDeleteRequest(reference: fileReference(path: "big.png"), message: "Delete", targetBranch: "main", allowBlindOverwrite: true),
            context: authenticatedContext
        )

        #expect(result.commitSHA == "commit-sha")
        let requests = await client.requests
        #expect(requests.map(\.method) == ["GET", "DELETE"])
        #expect(requests[1].bodyString.contains(#""sha":"blob-sha""#))
    }


    @Test func listTreeReadsAFolderAtAnyDepthInOneRequest() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"sha":"t","truncated":false,"tree":[{"path":"plan.md","mode":"100644","type":"blob","size":12},{"path":"systems","mode":"040000","type":"tree"},{"path":"systems/camera.md","mode":"100644","type":"blob","size":40},{"path":"link","mode":"120000","type":"blob"},{"path":"vendor","mode":"160000","type":"commit"}]}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let tree = try await provider.listTree(GitFileReference(repository: repositoryReference, path: "docs/guide", ref: "feature/x"), context: authenticatedContext)

        #expect(tree.items.map(\.path) == ["docs/guide/plan.md", "docs/guide/systems", "docs/guide/systems/camera.md", "docs/guide/link", "docs/guide/vendor"])
        #expect(tree.items.map(\.type) == [.file, .directory, .file, .symlink, .submodule])
        #expect(tree.items[2].name == "camera.md")
        #expect(tree.truncated == false)
        let requests = await client.requests
        #expect(requests.count == 1)
        #expect(requests[0].url.absoluteString == "https://api.github.com/repos/owner/repo/git/trees/feature%2Fx%3Adocs%2Fguide?recursive=1")
    }

    @Test func listTreeOfTheRepositoryRootNamesOnlyTheRef() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(statusCode: 200, body: Data(#"{"tree":[],"truncated":true}"#.utf8))])
        let provider = GitHubProvider(httpClient: client)

        let tree = try await provider.listTree(GitFileReference(repository: repositoryReference, path: "", ref: "main"), context: authenticatedContext)

        #expect(tree.truncated)
        #expect(await client.requests.first?.url.absoluteString == "https://api.github.com/repos/owner/repo/git/trees/main?recursive=1")
    }


    @Test func listTreeKeepsTheObjectIds() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"tree":[{"path":"a","mode":"040000","type":"tree","sha":"t1"},{"path":"a/b.md","mode":"100644","type":"blob","size":3,"sha":"b1"}],"truncated":false}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let tree = try await provider.listTree(GitFileReference(repository: repositoryReference, path: "", ref: "0123abc"), context: authenticatedContext)

        #expect(tree.items.map(\.id) == ["t1", "b1"])
        #expect(provider.capabilities.contains(.snapshotRead))
    }

    @Test func headCommitReadsTheBranchRef() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"{"ref":"refs/heads/feature/x","object":{"sha":"c0ffee","type":"commit"}}"#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let head = try await provider.headCommit(repository: repositoryReference, branch: "feature/x", context: authenticatedContext)

        #expect(head == "c0ffee")
        let requests = await client.requests
        #expect(requests.count == 1)
        #expect(requests[0].url.absoluteString == "https://api.github.com/repos/owner/repo/git/ref/heads/feature/x")
    }

    @Test func readBlobAsksForRawBytesById() async throws {
        let client = RecordingHTTPClient(responses: [HTTPResponse(statusCode: 200, body: Data("hello".utf8))])
        let provider = GitHubProvider(httpClient: client)

        let data = try await provider.readBlob(id: "b1", repository: repositoryReference, context: authenticatedContext)

        #expect(String(decoding: data, as: UTF8.self) == "hello")
        let request = await client.requests.first
        #expect(request?.url.absoluteString == "https://api.github.com/repos/owner/repo/git/blobs/b1")
        #expect(request?.headers["Accept"] == "application/vnd.github.raw+json")
    }

    @Test func readBlobOfAnUnknownIdIsNotFound() async throws {
        let provider = GitHubProvider(httpClient: RecordingHTTPClient(responses: [HTTPResponse(statusCode: 404)]))
        await #expect(throws: GitPontError.self) {
            _ = try await provider.readBlob(id: "gone", repository: repositoryReference, context: authenticatedContext)
        }
    }

    @Test func webURLPointsAtTheFilePage() {
        let provider = GitHubProvider(httpClient: MockHTTPClient())
        let url = provider.webURL(for: GitFileReference(repository: repositoryReference, path: "docs/My Plan.md", ref: "feature/x"))
        #expect(url?.absoluteString == "https://github.com/owner/repo/blob/feature/x/docs/My%20Plan.md")
    }

}

private final class RecordedResponseURLProtocol: URLProtocol {
    nonisolated(unsafe) static var response: (Int, [String: String], Data) = (200, [:], Data())
    nonisolated(unsafe) static var lastIfNoneMatch: String?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastIfNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
        let (status, headers, body) = Self.response
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private struct MockHTTPClient: HTTPClient {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        HTTPResponse(statusCode: 200)
    }
}

private let repositoryReference = GitRepositoryReference(instance: .github, namespace: "owner", name: "repo")

private func fileReference(path: String) -> GitFileReference {
    GitFileReference(repository: repositoryReference, path: path, ref: "main")
}

private let unauthenticatedContext = GitProviderRequestContext(connection: nil, credential: nil)

private let authenticatedContext = GitProviderRequestContext(
    connection: GitConnection(
        id: "connection",
        instance: .github,
        accountID: "1",
        accountLogin: "octocat",
        authMethod: .personalAccessToken,
        createdAt: Date(timeIntervalSince1970: 0),
        updatedAt: Date(timeIntervalSince1970: 0)
    ),
    credential: GitCredential(accessToken: "secret-token")
)

private actor RecordingHTTPClient: HTTPClient {
    private var responses: [HTTPResponse]
    private(set) var requests: [HTTPRequest] = []

    init(responses: [HTTPResponse]) {
        self.responses = responses
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else {
            return HTTPResponse(statusCode: 500)
        }
        return responses.removeFirst()
    }
}

private extension HTTPRequest {
    var bodyString: String {
        body.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

private func fixtureData(_ path: String) throws -> Data {
    let fileURL = URL(fileURLWithPath: path)
    let url = Bundle.module.url(
        forResource: fileURL.deletingPathExtension().lastPathComponent,
        withExtension: fileURL.pathExtension
    )!
    return try Data(contentsOf: url)
}

@Suite("GitHubProvider history")
struct GitHubProviderHistoryTests {
    @Test func commitsListsNewestFirstWithPaging() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(
                statusCode: 200,
                headers: ["Link": #"<https://api.github.com/repositories/1/commits?page=3>; rel="next""#],
                body: Data(#"""
                [{"sha":"abc1234def","html_url":"https://github.com/owner/repo/commit/abc1234def",
                  "commit":{"message":"Fix the parser\n\nIt dropped the last line.","author":{"name":"Mona","email":"mona@example.com","date":"2026-11-20T08:45:00Z"}},
                  "parents":[{"sha":"p1"},{"sha":"p2"}]}]
                """#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let list = try await provider.commits(
            GitCommitHistoryQuery(repository: repositoryReference, ref: "main", path: "src/a.swift", page: 2, perPage: 20),
            context: authenticatedContext)

        let commit = try #require(list.items.first)
        #expect(commit.sha == "abc1234def")
        #expect(commit.subject == "Fix the parser")
        #expect(commit.body == "It dropped the last line.")
        #expect(commit.authorName == "Mona")
        #expect(commit.isMerge)
        #expect(commit.authoredAt == ISO8601DateFormatter().date(from: "2026-11-20T08:45:00Z"))
        #expect(list.truncated)
        let url = try #require(await client.requests.first?.url)
        let query = Set(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map { "\($0.name)=\($0.value ?? "")" } ?? [])
        #expect(url.path == "/repos/owner/repo/commits")
        #expect(query == ["sha=main", "path=src/a.swift", "page=2", "per_page=20"])
    }

    @Test func commitReadsFilesWithTheirPatches() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"""
            {"sha":"abc","commit":{"message":"Rename","author":{"name":"Mona","date":"2026-11-20T08:45:00Z"}},"parents":[{"sha":"p"}],
             "files":[
               {"filename":"b.txt","previous_filename":"a.txt","status":"renamed","additions":1,"deletions":1,"patch":"@@ -1 +1 @@\n-a\n+b"},
               {"filename":"logo.png","status":"added","additions":0,"deletions":0}
             ]}
            """#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let detail = try await provider.commit(sha: "abc", repository: repositoryReference, context: authenticatedContext)

        #expect(detail.files.count == 2)
        #expect(detail.files[0].status == .renamed)
        #expect(detail.files[0].previousPath == "a.txt")
        #expect(detail.files[0].patch == "@@ -1 +1 @@\n-a\n+b\n")
        #expect(detail.files[1].isBinary)
        #expect(detail.filesTruncated == false)
        #expect(await client.requests.first?.url.path == "/repos/owner/repo/commits/abc")
    }

    @Test func pullRequestsCarryStateAuthorAndDraft() async throws {
        let client = RecordingHTTPClient(responses: [
            HTTPResponse(statusCode: 200, body: Data(#"""
            [{"id":1,"number":7,"title":"Add dark mode","body":"Follows the system.","state":"closed","draft":false,
              "merged_at":"2026-11-21T10:00:00Z","created_at":"2026-11-19T10:00:00Z","updated_at":"2026-11-21T10:00:00Z",
              "html_url":"https://github.com/owner/repo/pull/7","user":{"login":"alex"},"head":{"ref":"dark"},"base":{"ref":"main"}},
             {"id":2,"number":8,"title":"WIP","state":"open","draft":true,"html_url":"https://github.com/owner/repo/pull/8",
              "head":{"ref":"wip"},"base":{"ref":"main"}}]
            """#.utf8))
        ])
        let provider = GitHubProvider(httpClient: client)

        let list = try await provider.pullRequests(
            GitPullRequestListQuery(repository: repositoryReference, filter: .all),
            context: authenticatedContext)

        #expect(list.items.map(\.state) == [.merged, .open])
        #expect(list.items[0].authorName == "alex")
        #expect(list.items[0].body == "Follows the system.")
        #expect(list.items[1].isDraft)
        #expect(list.truncated == false)
        let url = try #require(await client.requests.first?.url)
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "state", value: "all")) == true)
    }
}
