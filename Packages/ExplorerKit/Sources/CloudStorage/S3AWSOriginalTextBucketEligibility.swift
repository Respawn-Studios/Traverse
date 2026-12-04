import Foundation

@_spi(ApplicationOwnership)
public enum S3AWSOriginalTextBucketFailure: Error, Equatable, Sendable {
    case unavailable, versioning, ownership, objectLock, lifecycle, acl, publicAccess, policy, replication, encryption

    public var userMessage: String {
        switch self {
        case .unavailable: "Traverse could not check the AWS S3 bucket for saving to the original."
        case .versioning: "Saving to the original requires bucket versioning to be enabled."
        case .ownership: "Saving to the original requires bucket owner enforced object ownership."
        case .objectLock: "Traverse could not confirm that the bucket has no Object Lock configuration."
        case .lifecycle: "Traverse could not confirm that the bucket has no lifecycle configuration."
        case .acl: "Traverse could not verify the bucket owner's exclusive ACL grant."
        case .publicAccess: "Saving to the original requires all four bucket Block Public Access settings."
        case .policy: "Traverse could not confirm from the owner's account that the bucket has no policy."
        case .replication: "Traverse could not confirm that the bucket has no replication configuration."
        case .encryption: "Saving to the original requires Amazon S3 managed default encryption."
        }
    }
}

enum S3AWSOriginalTextBucketEligibility {
    static func requireVersioning(_ reply: BoundedProviderHTTPS.Reply) throws {
        let versioning = try decode(reply, failure: .versioning, with: S3BucketVersioning.decode)
        guard versioning.state == .enabled else { throw S3AWSOriginalTextBucketFailure.versioning }
    }

    static func canonicalBucketOwner(_ reply: BoundedProviderHTTPS.Reply) throws -> String {
        try S3EarlierTextPromotionEligibility.canonicalOwnerOnlyACL(reply, version: nil,
                                                                    failure: S3AWSOriginalTextBucketFailure.acl)
    }

    static func requirePublicAccessBlock(_ reply: BoundedProviderHTTPS.Reply) throws {
        let block = try decode(reply, failure: .publicAccess, with: S3BucketPublicAccess.decode)
        guard block.blocksNewPublicACLs, block.ignoresPublicACLs, block.blocksNewPublicPolicies, block.restrictsPublicBuckets
        else { throw S3AWSOriginalTextBucketFailure.publicAccess }
    }

    static func requireNoPolicy(_ reply: BoundedProviderHTTPS.Reply, bucket: String) throws {
        // A nonpublic bucket policy can still grant access to another account.
        try S3EarlierTextPromotionEligibility.requireAbsentConfiguration(reply, code: "NoSuchBucketPolicy", bucket: bucket,
                                                                        failure: S3AWSOriginalTextBucketFailure.policy)
    }

    static func requireNoReplication(_ reply: BoundedProviderHTTPS.Reply, bucket: String) throws {
        try S3EarlierTextPromotionEligibility.requireAbsentConfiguration(reply, code: "ReplicationConfigurationNotFoundError",
                                                                        bucket: bucket, failure: S3AWSOriginalTextBucketFailure.replication)
    }

    static func requireS3ManagedEncryption(_ reply: BoundedProviderHTTPS.Reply) throws {
        let encryption = try decode(reply, failure: .encryption, with: S3BucketEncryption.decode)
        guard encryption.algorithm == .s3Managed, encryption.bucketKeyEnabled != true
        else { throw S3AWSOriginalTextBucketFailure.encryption }
    }

    private static func decode<Configuration>(_ reply: BoundedProviderHTTPS.Reply, failure: S3AWSOriginalTextBucketFailure,
                                               with decode: (Data) throws -> Configuration) throws -> Configuration {
        guard reply.status == 200, reply.headers["x-amz-request-charged"] == nil else { throw failure }
        do { return try decode(reply.body) }
        catch is CancellationError { throw CancellationError() }
        catch { throw failure }
    }
}
