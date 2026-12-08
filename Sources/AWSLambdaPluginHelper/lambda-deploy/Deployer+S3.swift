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
import SotoCore

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

@available(LambdaSwift 2.0, *)
extension Deployer {
    // MARK: - S3 Staging

    /// AWS Lambda direct upload limit (50 MB compressed).
    /// Archives larger than this must be staged through S3.
    static let directUploadLimit: Int64 = 50 * 1024 * 1024

    /// Formats a non-negative value to one decimal place (e.g. `12.34` -> `"12.3"`).
    ///
    /// Replaces `String(format: "%.1f", value)`, which lives in full Foundation, with an
    /// arithmetic formatter so this stays on FoundationEssentials on Linux. Intended for
    /// human-readable size messages, not for precise numeric formatting.
    static func oneDecimal(_ value: Double) -> String {
        let tenths = Int((value * 10).rounded())
        return "\(tenths / 10).\(tenths % 10)"
    }

    /// Constructs the deployment bucket name per the naming convention.
    /// Format: `swift-aws-lambda-runtime-<region>-<accountId>`
    static func deploymentBucketName(region: String, accountId: String) -> String {
        "swift-aws-lambda-runtime-\(region)-\(accountId)"
    }

    /// Ensures the S3 deployment bucket exists and is owned by `expectedOwner`. If the bucket does
    /// not exist, it is created.
    ///
    /// - Parameters:
    ///   - bucket: The bucket name.
    ///   - expectedOwner: The account ID that must own the bucket (the caller's account).
    ///   - region: The AWS region for the bucket.
    ///   - s3Client: The S3 client to use.
    ///   - verbose: Whether to emit verbose progress output.
    func ensureBucketExists(
        bucket: String,
        expectedOwner: String,
        region: Region,
        using s3Client: S3,
        verbose: Bool
    ) async throws {
        if verbose {
            print("[verbose] Checking if deployment bucket '\(bucket)' exists...")
        }

        do {
            _ = try await s3Client.headBucket(
                S3.HeadBucketRequest(bucket: bucket, expectedBucketOwner: expectedOwner)
            )
            if verbose {
                print("[verbose] Deployment bucket '\(bucket)' exists and is owned by account \(expectedOwner)")
            }
        } catch {
            switch Self.headBucketOutcome(of: error) {
            case .notFound:
                // Bucket does not exist, create it
                try await createBucket(bucket: bucket, region: region, using: s3Client, verbose: verbose)
            case .forbidden:
                // The bucket exists but is not owned by this account (or this account cannot access it)
                throw DeployerErrors.deploymentBucketNotOwned(bucket: bucket, expectedOwner: expectedOwner)
            case .other:
                throw error
            }
        }
    }

    enum HeadBucketOutcome {
        case notFound
        case forbidden
        case other
    }

    /// Classifies a failed `HeadBucket` call by its HTTP status, whichever Soto error type wraps it.
    static func headBucketOutcome(of error: any Error) -> HeadBucketOutcome {
        switch error {
        case let error as any AWSErrorType:
            // S3ErrorType, AWSResponseError and AWSClientError
            return outcome(for: error.context?.responseCode.code)
        case let error as AWSRawError:
            // HEAD responses have no body, so Soto can report them as raw errors
            return outcome(for: error.context.responseCode.code)
        default:
            return .other
        }
    }

    private static func outcome(for statusCode: UInt?) -> HeadBucketOutcome {
        switch statusCode {
        case 404: .notFound
        case 403: .forbidden
        default: .other
        }
    }

    /// Creates an S3 bucket. Includes `LocationConstraint` when the region is not `us-east-1`.
    private func createBucket(bucket: String, region: Region, using s3Client: S3, verbose: Bool) async throws {
        if verbose {
            print("[verbose] Creating deployment bucket '\(bucket)' in region '\(region.rawValue)'...")
        }

        let request: S3.CreateBucketRequest
        if region == .useast1 {
            request = S3.CreateBucketRequest(bucket: bucket)
        } else {
            let locationConstraint = S3.CreateBucketConfiguration(
                locationConstraint: S3.BucketLocationConstraint(rawValue: region.rawValue)
            )
            request = S3.CreateBucketRequest(bucket: bucket, createBucketConfiguration: locationConstraint)
        }

        do {
            _ = try await s3Client.createBucket(request)
            if verbose {
                print("[verbose] Deployment bucket '\(bucket)' created successfully")
            }
        } catch let error as S3ErrorType {
            throw DeployerErrors.awsAPIError(
                service: "S3",
                operation: "CreateBucket",
                message: error.context?.message ?? error.errorCode
            )
        }
    }

    /// Uploads a ZIP archive to S3 for deployment staging.
    /// - Parameters:
    ///   - bucket: The bucket to upload to.
    ///   - key: The object key.
    ///   - data: The ZIP archive data.
    ///   - expectedOwner: The account ID that must own the bucket; S3 rejects the upload otherwise.
    ///   - s3Client: The S3 client to use.
    ///   - verbose: Whether to emit verbose progress output.
    /// - Returns: The version ID of the uploaded object, or `nil` when the bucket is not versioned.
    @discardableResult
    func uploadToS3(
        bucket: String,
        key: String,
        data: Data,
        expectedOwner: String,
        using s3Client: S3,
        verbose: Bool
    ) async throws -> String? {
        if verbose {
            let sizeMB = Double(data.count) / (1024 * 1024)
            print("[verbose] Uploading archive to s3://\(bucket)/\(key) (\(Self.oneDecimal(sizeMB)) MB)...")
        }

        let request = S3.PutObjectRequest(
            body: AWSHTTPBody(bytes: data),
            bucket: bucket,
            expectedBucketOwner: expectedOwner,
            key: key
        )

        do {
            let response = try await s3Client.putObject(request)
            if verbose {
                print("[verbose] Upload to S3 completed successfully")
            }
            return response.versionId
        } catch let error as S3ErrorType {
            throw DeployerErrors.awsAPIError(
                service: "S3",
                operation: "PutObject",
                message: error.context?.message ?? error.errorCode
            )
        }
    }

    /// Deletes a staged S3 object after deployment completes.
    /// The bucket is retained for reuse by future deployments.
    /// - Parameters:
    ///   - bucket: The bucket containing the object.
    ///   - key: The object key to delete.
    ///   - expectedOwner: The account ID that must own the bucket; S3 rejects the delete otherwise.
    ///   - s3Client: The S3 client to use.
    ///   - verbose: Whether to emit verbose progress output.
    func deleteFromS3(
        bucket: String,
        key: String,
        expectedOwner: String,
        using s3Client: S3,
        verbose: Bool
    ) async throws {
        if verbose {
            print("[verbose] Cleaning up staged object s3://\(bucket)/\(key)...")
        }

        let request = S3.DeleteObjectRequest(bucket: bucket, expectedBucketOwner: expectedOwner, key: key)

        do {
            _ = try await s3Client.deleteObject(request)
            if verbose {
                print("[verbose] Staged object deleted successfully")
            }
        } catch let error as S3ErrorType {
            throw DeployerErrors.awsAPIError(
                service: "S3",
                operation: "DeleteObject",
                message: error.context?.message ?? error.errorCode
            )
        }
    }
}
