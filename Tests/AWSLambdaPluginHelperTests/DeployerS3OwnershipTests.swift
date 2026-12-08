//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftAWSLambdaRuntime open source project
//
// Copyright SwiftAWSLambdaRuntime project authors
// Copyright (c) Amazon.com, Inc. or its affiliates.
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftAWSLambdaRuntime project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Logging
import NIOCore
import NIOHTTP1
import SotoCore
import Synchronization
import Testing

@testable import AWSLambdaPluginHelper

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Recording HTTP client

/// An `AWSHTTPClient` that records every request and answers with a canned response, so the
/// S3 and Lambda calls made by the deployer can be inspected without network access.
@available(LambdaSwift 2.0, *)
final class RecordingHTTPClient: AWSHTTPClient {
    struct Recorded: Sendable {
        let method: HTTPMethod
        let path: String
        let headers: HTTPHeaders
        let body: String
    }

    typealias Responder = @Sendable (HTTPMethod, String) -> AWSHTTPResponse

    private let responder: Responder
    private let recorded = Mutex<[Recorded]>([])

    init(responder: @escaping Responder) {
        self.responder = responder
    }

    var requests: [Recorded] {
        recorded.withLock { $0 }
    }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let buffer = try await request.body.collect(upTo: .max)
        let entry = Recorded(
            method: request.method,
            path: request.url.path,
            headers: request.headers,
            body: String(buffer: buffer)
        )
        recorded.withLock { $0.append(entry) }
        return responder(request.method, request.url.path)
    }
}

@available(LambdaSwift 2.0, *)
private func makeClient(_ httpClient: RecordingHTTPClient) -> AWSClient {
    AWSClient(
        credentialProvider: .static(accessKeyId: "AKIDEXAMPLE", secretAccessKey: "secret"),
        retryPolicy: .noRetry,
        httpClient: httpClient
    )
}

private let callerAccount = "111122223333"
private let bucketName = "swift-aws-lambda-runtime-us-west-2-111122223333"
private let ownerHeader = "x-amz-expected-bucket-owner"

// MARK: - Bucket owner verification

@Suite("S3 staging verifies the deployment bucket owner")
struct DeployerS3OwnershipTests {

    @available(LambdaSwift 2.0, *)
    @Test("HeadBucket sends the caller's account as the expected bucket owner")
    func headBucketSendsExpectedOwner() async throws {
        let http = RecordingHTTPClient { _, _ in AWSHTTPResponse(status: .ok, headers: [:]) }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        try await Deployer().ensureBucketExists(
            bucket: bucketName,
            expectedOwner: callerAccount,
            region: .uswest2,
            using: s3,
            verbose: false
        )
        try await client.shutdown()

        let requests = http.requests
        #expect(requests.count == 1)
        #expect(requests.first?.method == .HEAD)
        #expect(requests.first?.headers[ownerHeader] == [callerAccount])
    }

    @available(LambdaSwift 2.0, *)
    @Test("A bucket owned by another account stops the deployment before anything is created or uploaded")
    func bucketOwnedByAnotherAccountIsRejected() async throws {
        // S3 answers 403 to HeadBucket when ExpectedBucketOwner does not match the actual owner.
        let http = RecordingHTTPClient { _, _ in AWSHTTPResponse(status: .forbidden, headers: [:]) }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        await #expect {
            try await Deployer().ensureBucketExists(
                bucket: bucketName,
                expectedOwner: callerAccount,
                region: .uswest2,
                using: s3,
                verbose: false
            )
        } throws: { error in
            guard case DeployerErrors.deploymentBucketNotOwned(let bucket, let owner) = error else {
                return false
            }
            return bucket == bucketName && owner == callerAccount
        }
        try await client.shutdown()

        let requests = http.requests
        #expect(requests.count == 1, "only HeadBucket may be sent; no CreateBucket or PutObject")
        #expect(requests.first?.method == .HEAD)
    }

    @available(LambdaSwift 2.0, *)
    @Test("A missing bucket is created")
    func missingBucketIsCreated() async throws {
        let http = RecordingHTTPClient { method, _ in
            method == .HEAD
                ? AWSHTTPResponse(status: .notFound, headers: [:])
                : AWSHTTPResponse(status: .ok, headers: [:])
        }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        try await Deployer().ensureBucketExists(
            bucket: bucketName,
            expectedOwner: callerAccount,
            region: .uswest2,
            using: s3,
            verbose: false
        )
        try await client.shutdown()

        let methods = http.requests.map(\.method)
        #expect(methods == [.HEAD, .PUT])
    }

    @available(LambdaSwift 2.0, *)
    @Test("Other HeadBucket failures are not mistaken for a missing bucket")
    func otherFailuresArePropagated() async throws {
        let http = RecordingHTTPClient { _, _ in AWSHTTPResponse(status: .internalServerError, headers: [:]) }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        await #expect(throws: (any Error).self) {
            try await Deployer().ensureBucketExists(
                bucket: bucketName,
                expectedOwner: callerAccount,
                region: .uswest2,
                using: s3,
                verbose: false
            )
        }
        try await client.shutdown()

        #expect(http.requests.map(\.method) == [.HEAD], "no CreateBucket after a non-404 failure")
    }

    @available(LambdaSwift 2.0, *)
    @Test("PutObject sends the expected bucket owner and returns the object version")
    func putObjectSendsExpectedOwnerAndReturnsVersion() async throws {
        let http = RecordingHTTPClient { _, _ in
            AWSHTTPResponse(status: .ok, headers: ["x-amz-version-id": "v-123"])
        }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        let version = try await Deployer().uploadToS3(
            bucket: bucketName,
            key: "MyFunction/MyFunction.zip",
            data: Data("zip".utf8),
            expectedOwner: callerAccount,
            using: s3,
            verbose: false
        )
        try await client.shutdown()

        #expect(version == "v-123")
        let request = try #require(http.requests.first)
        #expect(request.method == .PUT)
        #expect(request.headers[ownerHeader] == [callerAccount])
    }

    @available(LambdaSwift 2.0, *)
    @Test("PutObject to a bucket owned by another account fails")
    func putObjectToForeignBucketFails() async throws {
        let http = RecordingHTTPClient { _, _ in AWSHTTPResponse(status: .forbidden, headers: [:]) }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        await #expect(throws: (any Error).self) {
            try await Deployer().uploadToS3(
                bucket: bucketName,
                key: "MyFunction/MyFunction.zip",
                data: Data("zip".utf8),
                expectedOwner: callerAccount,
                using: s3,
                verbose: false
            )
        }
        try await client.shutdown()
    }

    @available(LambdaSwift 2.0, *)
    @Test("DeleteObject sends the expected bucket owner")
    func deleteObjectSendsExpectedOwner() async throws {
        let http = RecordingHTTPClient { _, _ in AWSHTTPResponse(status: .noContent, headers: [:]) }
        let client = makeClient(http)
        let s3 = S3(client: client, region: .uswest2)

        try await Deployer().deleteFromS3(
            bucket: bucketName,
            key: "MyFunction/MyFunction.zip",
            expectedOwner: callerAccount,
            using: s3,
            verbose: false
        )
        try await client.shutdown()

        let request = try #require(http.requests.first)
        #expect(request.method == .DELETE)
        #expect(request.headers[ownerHeader] == [callerAccount])
    }

    @available(LambdaSwift 2.0, *)
    @Test("deploymentBucketNotOwned explains the failure")
    func errorDescriptionNamesBucketAndOwner() {
        let error = DeployerErrors.deploymentBucketNotOwned(bucket: bucketName, expectedOwner: callerAccount)
        #expect(error.description.contains(bucketName))
        #expect(error.description.contains(callerAccount))
    }
}

// MARK: - Lambda receives the staged object version

@Suite("Lambda is pointed at the uploaded object version")
struct DeployerS3ObjectVersionTests {

    @available(LambdaSwift 2.0, *)
    @Test("UpdateFunctionCode carries S3ObjectVersion")
    func updateFunctionCodeSendsObjectVersion() async throws {
        let http = RecordingHTTPClient { _, _ in
            AWSHTTPResponse(status: .ok, headers: ["Content-Type": "application/json"], body: .init(string: "{}"))
        }
        let client = makeClient(http)
        let lambda = Lambda(client: client, region: .uswest2)

        try await Deployer().updateFunctionCode(
            name: "MyFunction",
            bucket: bucketName,
            key: "MyFunction/MyFunction.zip",
            objectVersion: "v-123",
            using: lambda,
            verbose: false
        )
        try await client.shutdown()

        let request = try #require(http.requests.first)
        #expect(request.body.contains("\"S3ObjectVersion\":\"v-123\""))
        #expect(request.body.contains("\"S3Bucket\":\"\(bucketName)\""))
    }

    @available(LambdaSwift 2.0, *)
    @Test("CreateFunction carries S3ObjectVersion")
    func createFunctionSendsObjectVersion() async throws {
        let http = RecordingHTTPClient { _, _ in
            AWSHTTPResponse(status: .created, headers: ["Content-Type": "application/json"], body: .init(string: "{}"))
        }
        let client = makeClient(http)
        let lambda = Lambda(client: client, region: .uswest2)

        try await Deployer().createFunction(
            name: "MyFunction",
            architecture: .arm64,
            role: "arn:aws:iam::111122223333:role/MyFunction-role",
            bucket: bucketName,
            key: "MyFunction/MyFunction.zip",
            objectVersion: "v-123",
            using: lambda,
            verbose: false
        )
        try await client.shutdown()

        let request = try #require(http.requests.first)
        #expect(request.body.contains("\"S3ObjectVersion\":\"v-123\""))
    }

    @available(LambdaSwift 2.0, *)
    @Test("No S3ObjectVersion is sent for an unversioned bucket")
    func noObjectVersionWhenUnversioned() async throws {
        let http = RecordingHTTPClient { _, _ in
            AWSHTTPResponse(status: .ok, headers: ["Content-Type": "application/json"], body: .init(string: "{}"))
        }
        let client = makeClient(http)
        let lambda = Lambda(client: client, region: .uswest2)

        try await Deployer().updateFunctionCode(
            name: "MyFunction",
            bucket: bucketName,
            key: "MyFunction/MyFunction.zip",
            using: lambda,
            verbose: false
        )
        try await client.shutdown()

        let request = try #require(http.requests.first)
        #expect(!request.body.contains("S3ObjectVersion"))
    }
}
