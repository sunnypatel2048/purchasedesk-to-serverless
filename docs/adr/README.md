# Architecture decision records

Why PurchaseDesk is migrated the way it is. Each record states the context, the decision, its consequences,
and the alternatives that were rejected and why.
Format: [Michael Nygard's ADR template](https://cognitect.com/blog/2011/11/15/documenting-architecture-decisions).

| ADR | Decision |
| --- | --- |
| [0001](0001-staged-migration.md) | Migrate in stages: replicate data, move reads by percentage, cut writes over once |
| [0002](0002-real-net-framework-legacy.md) | A real .NET Framework 4.8 legacy app, built without a Windows machine |
| [0003](0003-sql-server-2019-cu32-everywhere.md) | SQL Server 2019 CU32, Developer edition, everywhere (EC2 on the newest security build) |
| [0004](0004-cloudfront-function-front-door.md) | The front door is CloudFront, with a CloudFront Function reading weights from a KeyValueStore |
| [0005](0005-aurora-postgresql-serverless-v2.md) | Aurora PostgreSQL Serverless v2 as the target database |
| [0006](0006-lambda-dotnet10-arm64.md) | Lambda on the .NET 10 managed runtime, arm64, as the target compute |
| [0007](0007-terraform-three-layers.md) | Terraform in three layers: bootstrap, image and platform |
| [0008](0008-prebuilt-windows-image.md) | A pre-built Windows image, made with Packer |
| [0009](0009-golden-files-define-equivalent.md) | Recorded legacy responses (golden files) define "equivalent" |
| [0010](0010-releases-keyed-by-commit.md) | Releases keyed by commit, with a latest pointer in S3 |
| [0011](0011-private-network-without-nat.md) | A private network without NAT: gateway endpoints, two interface endpoints in one zone |
| [0012](0012-legacy-server-configured-by-ssm.md) | The legacy server is configured by a Systems Manager association, which Terraform waits for |
| [0013](0013-schema-migrations-through-the-data-api.md) | Schema migrations run through the RDS Data API, tested against PostgreSQL in Docker |
| [0014](0014-dms-replication-from-sql-server.md) | AWS DMS replicates SQL Server to Aurora, loading parents first, with no password in Terraform |
| [0015](0015-function-identity-iam-database-and-cognito.md) | The functions sign in to Aurora with IAM; clients authenticate with Cognito client credentials |
| [0016](0016-managed-runtime-without-snapstart.md) | The functions stay on the managed runtime, without SnapStart: measured, it does not pay |
| [0017](0017-observability-traces-alarms-dashboard.md) | X-Ray traces with database subsegments, native JSON logs, AWS metrics, five alarms and one dashboard |
| [0018](0018-business-rules-out-of-stored-procedures.md) | The business rules move out of the stored procedures into a tested C# library |
