# Habit Tracker on AWS

Everything is one CloudFormation template, [`habit-tracker.yaml`](habit-tracker.yaml). The same file deploys to
Floci (local test) and to a real AWS account in **us-east-1** (CloudFront's WAF ACL must live there).

```
 visitor ──HTTPS──> CloudFront ──(WAF + Shield)──┬── /*      ──> Application Load Balancer ─┐   (WAF)
                                                 └── /api/*  ──> API Gateway ───────────────┤   (WAF, Cognito, throttling)
                                                                                            │  X-Origin-Verify secret
  VPC 10.20.0.0/16, 2 Availability Zones                                                    ▼
  ├─ public  10.20.0.0/24, 10.20.1.0/24   load balancer, NAT gateway
  ├─ app     10.20.10.0/24, 10.20.11.0/24 EC2 Auto Scaling group (2-4 servers): website, gateway, service-a/b/c
  └─ db      10.20.20.0/24, 10.20.21.0/24 EC2 PostgreSQL 16 server (own encrypted disk)
```

| Requirement | How |
|---|---|
| **VPC** | 2 AZs; public / app / db subnets; app and db have no public IPs; NAT for outbound only; S3 gateway endpoint; VPC Flow Logs (rejected traffic) |
| **EC2** | App servers from a launch template (Amazon Linux 2023, IMDSv2 only, encrypted gp3, no SSH: Session Manager). Each runs [`docker-compose.ec2.yml`](docker-compose.ec2.yml) with images from ECR |
| **Elastic Load Balancer** | Application Load Balancer in the public subnets. Default answer **403**; forwards only requests with the secret `X-Origin-Verify` header that CloudFront / API Gateway add. Health checks every 15 s |
| **EC2 Auto Scaling** | min 2 / desired 2 / max 4 over 2 AZs, ELB health checks (a broken server is replaced), CPU target tracking at 50 % |
| **CloudFront** | The only public address. HTTPS for visitors, caches the website, `/api/*` to API Gateway (no caching) |
| **API Gateway** | REST API for `/api/*`: Cognito authorizer (valid token required, except sign-up / sign-in and the Google callback), throttling 50 req/s (burst 100), access logs, X-Ray tracing |
| **WAF** | CloudFront ACL: rate limit 2000 / 5 min per IP, Amazon IP reputation list, common rules. Regional ACL on the load balancer and API Gateway: rate limit 1000 / 5 min per IP, common rules, known bad inputs, SQL injection |
| **Shield** | Shield **Standard** protects CloudFront and the load balancer automatically, free. Shield **Advanced** (USD 3,000 / month) is ready behind `EnableShieldAdvanced=true` |
| **IAM** | App role and database role: each permission on one named resource (its own secrets, key, log groups, images, user pool, backup prefix). The only `*` is `ecr:GetAuthorizationToken`, which AWS does not allow to scope. AWS-managed service roles for Flow Logs, DLM, Backup and API Gateway logs |
| **Database** | PostgreSQL 16 on **one dedicated EC2 server** (not in the Auto Scaling group). Separate encrypted EBS data disk (kept as a snapshot if the stack is deleted). SSL only, scram-sha-256, only the two app subnets, only user `habitapp`. Password generated into Secrets Manager |
| **Scheduled snapshots** | DLM: database server disks every day 03:00 UTC (keep 7) and every Sunday (keep 4) |
| **Backup and recovery** | AWS Backup: whole database server daily (35 days) and monthly (1 year, cold storage after 30 days) in a KMS-encrypted vault. `pg_dump` every night 01:30 UTC to S3 (KMS, kept 35 days). Auto-recovery alarm moves the database server to healthy hardware; reboot alarm for OS failures. App servers hold no data (they are rebuilt) |
| **Monitoring (CloudWatch)** | Dashboard (alarms, load balancer, app servers, API Gateway, WAF, database server, refused requests from the gateway logs). Alarms → SNS (optional e-mail): unhealthy servers, 5xx, API 4xx spike, WAF blocks, database CPU, database auto-recover / reboot, unauthorized AWS calls, security changes, root account use; failed backups and Config rule breaks via EventBridge |
| **CloudTrail** | Every AWS API call, all regions, log file validation (tamper-evident), to the log archive and to CloudWatch Logs, where three metric filters drive the security alarms |
| **AWS Config** | Records every resource configuration and its history; 7 rules: encrypted volumes, no open SSH, IMDSv2, no public S3, VPC flow logs, CloudTrail on, no admin IAM policies |
| **Cost and Usage Report + Budget** | Daily CUR in Parquet (query it with Athena) in the log archive; monthly budget (default USD 100) alerts at 80 % spent and when the forecast passes 100 % |
| **S3 Glacier** | Log archive (CloudTrail, Config, CUR): Glacier after 90 days, Deep Archive after 1 year, kept 3 years. Backup exports: Glacier after 30 days. AWS Backup monthly copies: cold storage after 30 days |
| **AWS Artifact** | No API: compliance reports (SOC 1/2/3, ISO 27001, PCI DSS) are downloaded from the AWS console, Artifact → Reports |
| **Testing tools** | X-Ray: API Gateway traces every request, group for failing / slow ones. FIS: experiment that terminates one app server and stops if users see 5xx errors (proves Auto Scaling self-healing) |

## Deploy on local Floci

Use this mode for the course demo. PostgreSQL 16 runs on a dedicated emulated EC2 instance. With the local Floci environment running, fetch the service repos and build the images for the Floci registry.

```bash
bash scripts/get-services.sh
bash aws/deploy.sh floci
bash aws/push-images.sh floci
```

See [Tested on Floci](#tested-on-floci) for the instance startup and emulator verification details. The Service A filter counts HTTP `5xx` request events in `/habit-tracker/habits-service`. The alarm goes to `ALARM` at five or more events in five minutes, appears on the shared dashboard, and publishes to the shared SNS topic. An email subscription is optional.

To enable Google Calendar, provide `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in the shell environment for `aws/deploy.sh floci`. The template stores them in Floci Secrets Manager and outputs `GoogleRedirectUri`. Register the exact browser-reachable callback URL for this deployment in the Google OAuth client.

## Deploy to an AWS account

```bash
bash scripts/get-services.sh              # code of every service into ./services
bash aws/deploy.sh aws                    # or: floci   (optional: ALERT_EMAIL=you@x.com ADMIN_EMAIL=...)
bash aws/push-images.sh aws               # build the five images, push to ECR
aws autoscaling start-instance-refresh --auto-scaling-group-name habit-tracker-asg   # servers pick up the images
bash aws/verify.sh aws                    # includes backup and scaling tests
```

The website is the `WebsiteUrl` output. The first admin is `admin@example.com` (or `ADMIN_EMAIL`); its password
was generated by AWS: `aws secretsmanager get-secret-value --secret-id habit-tracker/admin`.

## Restore the database

```bash
# 1. latest nightly dump (on the database server, via Session Manager)
aws s3 ls s3://habit-tracker-backups-<account>/db-dumps/
aws s3 cp s3://habit-tracker-backups-<account>/db-dumps/<file>.dump /tmp/restore.dump
sudo -u postgres pg_restore --clean --if-exists -d habittracker /tmp/restore.dump
# 2. or a whole server / disk: AWS Backup console -> habit-tracker-vault -> recovery point -> Restore,
#    or create a volume from a DLM snapshot and attach it instead of the data disk.
```

## Tested on Floci

`deploy.sh floci`, then the real start scripts were run inside the Floci EC2 servers (Amazon Linux 2023),
the app stack ran inside the app subnet against the EC2 database, and `verify.sh floci` passed 53/53. CloudTrail security alarms were tested by sending CloudTrail-format records (all three alarms went to ALARM); self-healing by terminating an app server (replaced in about 15 s). Floci accepts
but does not keep a few settings (launch template disk encryption, CloudFront's WAF link, API stage throttling),
does not create DLM / Backup plans, the Config recorder, the CUR, the budget or the FIS template from CloudFormation (they were created through its APIs with the same
settings) has no EBS `CreateSnapshot`, no X-Ray groups, does not record CloudTrail events and runs FIS only in safe emulation mode; `verify.sh` says so on those lines. On real AWS every line reads the
live resource.
