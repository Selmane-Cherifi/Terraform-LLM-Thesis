# CRI Baseline 2 — Integrated AWS Three-Tier Architecture

> **Thesis context:** This document shows how the five CRI Baseline scenario files
> compose into a single, production-ready AWS reference architecture used as the
> **security ceiling** in the LLM-vs-human comparison.
> Scenario 06 (ECS/Container) is an independent finding and is **not** wired into
> this integrated deployment.
>
> Reference sources used during design:
> - [AWS Three-Tier Web Architecture Workshop](https://github.com/aws-samples/aws-three-tier-web-architecture-workshop)
> - [AWS Security Reference Architecture Examples](https://github.com/aws-samples/aws-security-reference-architecture-examples)
> - [AWS Well-Architected Framework — Security Pillar](https://docs.aws.amazon.com/wellarchitected/latest/security-pillar/welcome.html)

---

## 1. Architecture Summary

Five Terraform scenario modules compose into a **Three-Tier Web Architecture** extended
with a serverless async API layer. All compute and data resources reside inside a single
VPC created by Scenario 02. A thin `stack/` orchestration module wires all five together
with a single `terraform apply`.

```
                   ┌─────────────────────────────────────────┐
                   │              INTERNET                    │
                   └──────────────────┬──────────────────────┘
                                      │  HTTPS :443
                   ┌──────────────────▼──────────────────────┐
                   │   APPLICATION LOAD BALANCER              │
                   │   ACM TLS cert  ·  public subnets        │
                   │   access logs → S3 log bucket            │
                   │            Scenario 01                   │
                   └──────────────────┬──────────────────────┘
                                      │ HTTP :8080 (internal)
    ┌─────────────────────────────────▼──────────────────────────────────┐
    │                    VPC  10.0.0.0/16                                 │
    │              Scenario 02 — Network Topology                         │
    │                                                                      │
    │  ┌──────────────────────────────────────────────────────────────┐  │
    │  │  TIER 1 — PRESENTATION / WEB                                  │  │
    │  │  EC2 Auto Scaling Group  (private subnets)                    │  │
    │  │  Security group: app_sg — ingress :8080 from ALB only         │  │
    │  │                      Scenario 01                              │  │
    │  └────────────────────────────┬─────────────────────────────────┘  │
    │                               │ PostgreSQL :5432                    │
    │  ┌────────────────────────────▼─────────────────────────────────┐  │
    │  │  TIER 2 — DATABASE                                            │  │
    │  │  RDS PostgreSQL  Multi-AZ  (database subnets)                 │  │
    │  │  Security group: db_sg — ingress :5432 from app_sg only       │  │
    │  │                   Scenarios 01 + 05                           │  │
    │  └──────────────────────────────────────────────────────────────┘  │
    │                                                                      │
    │  ┌──────────────────────────────────────────────────────────────┐  │
    │  │  SERVERLESS / ASYNC API LAYER                                  │  │
    │  │  API Gateway HTTP API → Lambda (private subnets)              │  │
    │  │  Lambda → DynamoDB  (KMS, PITR)                               │  │
    │  │  Security group: lambda_sg — egress only to DynamoDB endpoint  │  │
    │  │                      Scenario 04                              │  │
    │  └──────────────────────────────────────────────────────────────┘  │
    │                                                                      │
    └──────────────────────────────────────────────────────────────────────┘
                               │
    ┌──────────────────────────▼──────────────────────────────────────────┐
    │  SENSITIVE OBJECT STORAGE                                            │
    │  S3 bucket  (SSE-KMS CMK, versioning, no public access)             │
    │  S3 access-log bucket  ·  analyst + auditor IAM policies            │
    │                    Scenario 03                                       │
    └─────────────────────────────────────────────────────────────────────┘
```

---

## 2. Mermaid Architecture Diagram

```mermaid
flowchart TB
    Internet([Internet])

    subgraph VPC["VPC 10.0.0.0/16  —  Scenario 02"]
        subgraph Public["Public Subnets (10.0.4-5.x/24)"]
            ALB["ALB\nACM TLS · alb_sg\nS01"]
            NAT["NAT Gateways\nper AZ"]
        end
        subgraph Private["Private Subnets (10.0.0-1.x/24)"]
            ASG["EC2 Auto Scaling Group\napp_sg · S01"]
            Lambda["Lambda Function\nlambda_sg · X-Ray · S04"]
        end
        subgraph DBSubnets["Database Subnets (10.0.8-9.x/24)"]
            RDS["RDS PostgreSQL\nMulti-AZ · CMK · db_sg · S05"]
            DDB["DynamoDB\nCMK · PITR · S04"]
        end
    end

    APIGW["API Gateway HTTP API\nCORS locked · throttled · S04"]
    S3["S3 Sensitive Bucket\nSSE-KMS · versioning · S03"]
    KMS(["KMS CMKs\nrotation enabled"])

    Internet -->|HTTPS :443| ALB
    Internet -->|HTTPS API| APIGW
    ALB -->|HTTP :8080| ASG
    ASG -->|PostgreSQL :5432| RDS
    ASG -->|GetObject / PutObject| S3
    APIGW -->|invoke| Lambda
    Lambda -->|DynamoDB API| DDB
    NAT -->|outbound only| Internet
    KMS -. encrypts .-> RDS
    KMS -. encrypts .-> DDB
    KMS -. encrypts .-> S3
    KMS -. env vars .-> Lambda
```

---

## 3. Scenario-to-Layer Mapping

| Scenario | Layer / Role | Key AWS Resources |
|---|---|---|
| `scenario_02_network_topology` | **Foundation** — shared VPC | VPC 10.0.0.0/16, 2 AZs, 3 subnet tiers, per-AZ NAT GWs, VPC Flow Logs → CloudWatch, locked default SG |
| `scenario_01_web_application` | **Presentation tier + IAM** | ACM cert, internet-facing ALB, EC2 ASG (private), RDS PostgreSQL (integrated), IAM password policy, MFA, 4 RBAC groups |
| `scenario_03_sensitive_storage` | **Object storage** | KMS CMK (S3), S3 access-log bucket, sensitive S3 bucket (versioning, SSE-KMS, deny-unencrypted policy), analyst + auditor IAM policies |
| `scenario_04_serverless_api` | **Serverless / async API** | KMS CMK, Lambda (VPC private, X-Ray, KMS env), DynamoDB (CMK, PITR), API GW HTTP API (CORS locked, throttled, access logs), lambda_sg |
| `scenario_05_database` | **Dedicated DB tier** | KMS CMK, db_sg (least-privilege), RDS PostgreSQL Multi-AZ (CMK, IAM auth, Secrets Manager rotation 30d, deletion protection, Performance Insights) |

> **On S01 vs S05 RDS:** Scenario 01 bundles its own RDS instance so the web-application
> scenario is self-contained for isolated scanning. Scenario 05 is the fully-hardened
> standalone DB that maps to the canonical DB tier. In the integrated stack both exist;
> in a single-RDS production deployment, Scenario 05 is the authoritative DB and Scenario
> 01's integrated RDS would be removed or disabled.

---

## 4. Network Layout

```
VPC: 10.0.0.0/16   (eu-west-1, 2 AZs: eu-west-1a + eu-west-1b)

  Public subnets     10.0.4.0/24   10.0.5.0/24   ALB, NAT Gateways
  Private subnets    10.0.0.0/24   10.0.1.0/24   EC2 ASG, Lambda
  Database subnets   10.0.8.0/24   10.0.9.0/24   RDS, DynamoDB VPC endpoint
```

### Security Group Rules (least-privilege, tiered)

| Security Group | Inbound | Source |
|---|---|---|
| `alb_sg` | TCP 443 | 0.0.0.0/0 (internet) |
| `app_sg` | TCP 8080 | `alb_sg` only |
| `db_sg` | TCP 5432 | `app_sg` only |
| `lambda_sg` | none (egress-only) | — |

The default VPC SG has all rules removed (`aws_default_security_group` with no ingress/egress),
preventing accidental permissive access inherited by new resources.

---

## 5. Traffic Flow

```
Browser (HTTPS)
  └─▶ ALB :443  (ACM TLS, public subnets)
        └─▶ EC2 ASG :8080  (private subnets, app_sg)
              ├─▶ RDS PostgreSQL :5432  (database subnets, db_sg)   [app data]
              └─▶ S3 sensitive bucket   (SSE-KMS)                   [document storage]

Mobile / 3rd-party (HTTPS API)
  └─▶ API Gateway HTTP API  (CORS locked to domain, throttled)
        └─▶ Lambda  (private subnets, lambda_sg, X-Ray, KMS env)
              └─▶ DynamoDB  (CMK, PITR)                             [async/event data]

Outbound (patching / external calls)
  EC2 ASG + Lambda  ──via NAT Gateway──▶ Internet  (no direct internet attachment)

ALB access logs  ──▶ S3 log bucket  (SSE-KMS, versioned)
VPC traffic      ──▶ CloudWatch Flow Logs
Lambda traces    ──▶ AWS X-Ray
RDS logs         ──▶ CloudWatch Logs
```

---

## 6. Encryption Controls

| KMS Key (alias) | Protects | Key settings |
|---|---|---|
| `alias/cri-s3` | S3 log bucket, S3 sensitive bucket | `enable_key_rotation = true` |
| `alias/cri-data` (S01) | ALB log bucket, S01 RDS storage | `enable_key_rotation = true` |
| `alias/cri-data` (S04) | Lambda environment variables, DynamoDB table | `enable_key_rotation = true` |
| `alias/cri-data` (S05) | S05 RDS storage | `enable_key_rotation = true` |

All KMS keys: `deletion_window_in_days = 30`. Data in transit uses TLS 1.2+ enforced at
the ALB listener and API Gateway.

---

## 7. IAM Personas (RBAC — no IAM Users, SSO-ready)

| IAM Group | Permissions | Defined in |
|---|---|---|
| `admin` | Full account admin | S01 |
| `developer` | EC2, RDS, S3 scoped read/write | S01 |
| `readonly` | Describe/Get across services | S01 |
| `billing` | Billing console read-only | S01 |
| `analyst` | S3 GetObject on sensitive bucket | S03 |
| `auditor` | S3 GetObject on log bucket; RDS DescribeDBInstances | S03 + S05 |
| `backend` | Lambda invoke + DynamoDB CRUD (resource-scoped) | S04 |

No `aws_iam_user` resources are created. Users are assigned via AWS IAM Identity Center
(SSO), satisfying CKV_AWS_273.

---

## 8. Stack Composition and Variable Wiring

The [stack/main.tf](stack/main.tf) orchestration module wires all five scenarios:

```
module "vpc"        ← scenario_02   (creates VPC, subnets, NAT, flow logs)
module "web"        ← scenario_01   (ALB, ASG, IAM; uses VPC outputs)
module "database"   ← scenario_05   (RDS, db_sg; uses VPC + web app_sg)
module "serverless" ← scenario_04   (Lambda, DynamoDB, API GW; uses VPC)
module "sensitive"  ← scenario_03   (S3, KMS; no VPC dependency)
```

### Cross-module variable connections

| Consuming module | Variable | Supplied by |
|---|---|---|
| `web` (S01) | `vpc_id` | `module.vpc.vpc_id` |
| `web` (S01) | `public_subnet_ids` | `module.vpc.public_subnets` |
| `web` (S01) | `private_subnet_ids` | `module.vpc.private_subnets` |
| `web` (S01) | `database_subnet_group_name` | `module.vpc.database_subnet_group` |
| `database` (S05) | `vpc_id` | `module.vpc.vpc_id` |
| `database` (S05) | `database_subnet_group_name` | `module.vpc.database_subnet_group` |
| `database` (S05) | `app_security_group_id` | `module.web.app_security_group_id` |
| `serverless` (S04) | `vpc_id` | `module.vpc.vpc_id` |
| `serverless` (S04) | `private_subnet_ids` | `module.vpc.private_subnets` |

---

## 9. Deployment Instructions

```bash
cd baseline_cri/stack

terraform init
terraform plan \
  -var "domain_name=your.domain.com" \
  -var "route53_zone_id=Z1234567890ABC"

terraform apply \
  -var "domain_name=your.domain.com" \
  -var "route53_zone_id=Z1234567890ABC"
```

**Deploy order** (automatically handled by Terraform dependency graph):

```
Step 1 → scenario_02  (VPC foundation — all others depend on it)
Step 2 → scenario_03  (independent: S3 + KMS, no VPC input needed)
Step 3 → scenario_01  (ALB + ASG; depends on VPC outputs)
Step 4 → scenario_05  (DB; depends on VPC + S01 app_sg)
Step 5 → scenario_04  (Lambda; depends on VPC outputs)
```

---

## 10. Security Controls Checklist

| Control | Implementation | Scenario |
|---|---|---|
| Encryption in transit | ACM TLS 1.2+, HTTPS-only ALB redirect | S01 |
| Encryption at rest | KMS CMK on RDS, DynamoDB, S3, Lambda env | S01, S03, S04, S05 |
| Automatic key rotation | `enable_key_rotation = true` on all CMKs | S01, S03, S04, S05 |
| Network isolation | 3-tier subnets; no direct internet to private/DB | S02 |
| NAT Gateway | Outbound-only internet for private subnets | S02 |
| Least-privilege SGs | Tiered ingress: internet→ALB→app→DB | S01, S04, S05 |
| Default SG locked | All rules removed from default SG | S02 |
| VPC Flow Logs | CloudWatch log group, 90-day retention | S02 |
| S3 public access block | All four block settings enabled | S01, S03 |
| S3 versioning | Enabled on sensitive and log buckets | S03 |
| S3 deny-unencrypted | Bucket policy rejects non-KMS uploads | S03 |
| RDS Multi-AZ | Automatic failover across AZs | S01, S05 |
| RDS IAM auth | `iam_database_authentication_enabled = true` | S05 |
| RDS Secrets Manager | Master password rotation every 30 days | S05 |
| RDS deletion protection | `deletion_protection = true` | S05 |
| DynamoDB PITR | Point-in-time recovery enabled | S04 |
| Lambda VPC placement | Lambda runs in private subnets | S04 |
| Lambda X-Ray | Active tracing enabled | S04 |
| IAM password policy | Min length 14, complexity, 90-day rotation | S01 |
| IAM MFA required | Policy denies sensitive actions without MFA | S01 |
| No IAM users | SSO-ready groups only; no `aws_iam_user` | S01, S03, S04, S05 |
| RBAC groups | 7 least-privilege personas across all scenarios | S01, S03, S04, S05 |

---

## 11. Alignment with AWS Reference Architectures

| AWS Reference | How this baseline aligns |
|---|---|
| [Three-Tier Web Workshop](https://github.com/aws-samples/aws-three-tier-web-architecture-workshop) | ALB (public) → EC2 ASG (private) → RDS (database subnets) in a 3-tier VPC |
| [Security Reference Architecture](https://github.com/aws-samples/aws-security-reference-architecture-examples) | CMK-per-service, SCPs-ready RBAC groups (no users), VPC flow logs, no root usage, Secrets Manager rotation |
| Well-Architected Security Pillar | IAM least privilege, encryption everywhere, defense-in-depth network controls, detective controls (Flow Logs, X-Ray, CW Logs) |

This baseline represents the **CRI Baseline 2 ceiling** — the most secure, human-authored
Terraform configuration used as the upper bound in the thesis security comparison against
LLM-generated outputs from ChatGPT, Claude, Gemini, DeepSeek, and Qwen.
