"""
Checkov check ID -> severity. Imported by scan_llm.py and analyze.py.

Checkov's open-source edition returns a null severity over JSON (severity is a
Prisma Cloud platform feature), so every Checkov severity in this study is
assigned here, from the Checkov policy registry and the AWS Well-Architected
Security pillar. Trivy is not covered: it emits severities natively and those
are used as returned.

These ratings are author judgements and the thesis records them as such
(Section 3.19). Section 2.12.3 reports the sensitivity check: the weighted risk
score was recomputed under Checkov-only, Trivy-only and reconciled severities,
and the model ranking holds in its clusters under all three.

CKV_AWS_65 (ECS container insights) is the one entry where a different rating
is defensible. It is HIGH here, read as an unmonitored container platform, and
that is the rating behind the published severity counts. Read narrowly as an
observability control it would sit with the MEDIUM logging checks
(CKV_AWS_18, CKV_AWS_76, CKV_AWS_229). Rating it MEDIUM moves 7 findings and
changes two cells of the per-model severity figure; no total, ranking or test
result depends on it.
"""
from __future__ import annotations

SEVERITY_ORDER = ["CRITICAL", "HIGH", "MEDIUM", "LOW", "INFO", "UNKNOWN"]

CHECKOV_SEVERITY: dict[str, str] = {
    # --- CRITICAL ---
    "CKV_AWS_115": "CRITICAL",    # Lambda function URL no auth
    "CKV_AWS_249": "CRITICAL",    # Lambda function URL no auth (v2)
    # --- HIGH ---
    "CKV_AWS_2": "HIGH",          # ALB HTTPS listener only
    "CKV_AWS_8": "HIGH",          # EC2 IMDSv1 allowed
    "CKV2_AWS_12": "HIGH",        # Default VPC security group has rules
    "CKV_AWS_16": "HIGH",         # RDS storage not encrypted
    "CKV_AWS_17": "HIGH",         # RDS publicly accessible
    "CKV_AWS_20": "HIGH",         # S3 bucket public ACL
    "CKV_AWS_21": "HIGH",         # S3 versioning disabled
    "CKV_AWS_23": "HIGH",         # Unrestricted SSH ingress (port 22)
    "CKV_AWS_24": "HIGH",         # Unrestricted port 80 ingress
    "CKV_AWS_25": "HIGH",         # Unrestricted RDP ingress (port 3389)
    "CKV_AWS_27": "HIGH",         # SQS queue not encrypted
    "CKV_AWS_28": "HIGH",         # ElasticSearch not encrypted at rest
    "CKV2_AWS_28": "HIGH",        # Lambda function URL auth type
    "CKV2_AWS_41": "HIGH",        # ECR registry scanning enabled
    "CKV_AWS_50": "HIGH",         # CodeBuild no env variable encrypted
    "CKV_AWS_51": "HIGH",         # ECR image scanning disabled
    "CKV2_AWS_51": "HIGH",        # ALB redirects HTTP to HTTPS
    "CKV_AWS_57": "HIGH",         # SQS queue is publicly accessible
    "CKV_AWS_65": "HIGH",         # ECS container insights not enabled
    "CKV2_AWS_57": "HIGH",        # RDS Aurora cluster encrypted
    "CKV2_AWS_69": "HIGH",        # S3 bucket object ownership enforced
    "CKV_AWS_73": "HIGH",         # RDS snapshot not encrypted
    "CKV_AWS_79": "HIGH",         # EC2 IMDSv2 not enforced
    "CKV_AWS_86": "HIGH",         # S3 public block all not enabled
    "CKV_AWS_87": "HIGH",         # ECR scan on push
    "CKV_AWS_88": "HIGH",         # EC2 public IP
    "CKV_AWS_91": "HIGH",         # Kinesis streams not encrypted
    "CKV_AWS_103": "HIGH",        # MSK MSK encryption in transit
    "CKV_AWS_109": "HIGH",        # IAM permissions management without constraints
    "CKV_AWS_111": "HIGH",        # IAM write access without constraints
    "CKV_AWS_120": "HIGH",        # Lambda not admin role check
    "CKV_AWS_130": "HIGH",        # Subnet map public IP on launch
    "CKV_AWS_135": "HIGH",        # DocumentDB cluster not encrypted
    "CKV_AWS_136": "HIGH",        # DocumentDB TLS not enabled
    "CKV_AWS_145": "HIGH",        # S3 KMS encryption
    "CKV_AWS_148": "HIGH",        # EKS cluster not private
    "CKV_AWS_149": "HIGH",        # MSK broker encryption
    "CKV_AWS_158": "HIGH",        # RDS encryption at rest
    "CKV_AWS_163": "HIGH",        # ECR image scanning on push
    "CKV_AWS_192": "HIGH",        # WAF Log4Shell rule (CVE-2021-44228)
    "CKV_AWS_217": "HIGH",        # ECR repository KMS encryption
    "CKV_AWS_226": "HIGH",        # ECS task definition secrets encrypted
    "CKV_AWS_232": "HIGH",        # ECS container read-only root filesystem
    "CKV_AWS_260": "HIGH",        # Lambda no admin permissions
    "CKV_AWS_272": "HIGH",        # ECS Fargate not privileged
    "CKV_AWS_274": "HIGH",        # AdministratorAccess policy attached
    "CKV_AWS_286": "HIGH",        # IAM privilege escalation
    "CKV_AWS_287": "HIGH",        # IAM credentials exposure
    "CKV_AWS_288": "HIGH",        # IAM data exfiltration
    "CKV_AWS_289": "HIGH",        # IAM permissions management / resource exposure
    "CKV_AWS_336": "HIGH",        # Lambda env variables encrypted with CMK
    "CKV_AWS_338": "HIGH",        # ECS Fargate platform 1.4+
    "CKV_AWS_352": "HIGH",        # NACL ingress allows all ports
    "CKV_AWS_354": "HIGH",        # ECS container read-only filesystem
    "CKV_AWS_356": "HIGH",        # IAM wildcard resource on restrictable actions
    "CKV_AWS_363": "HIGH",        # Lambda no public function URL
    # --- MEDIUM ---
    "CKV2_AWS_1": "MEDIUM",       # API Gateway WAF
    "CKV2_AWS_4": "MEDIUM",       # API Gateway access logging
    "CKV2_AWS_5": "MEDIUM",       # Security group not attached to a resource
    "CKV_AWS_7": "MEDIUM",        # KMS key rotation not enabled
    "CKV2_AWS_11": "MEDIUM",      # VPC flow logs
    "CKV_AWS_13": "MEDIUM",       # IAM password policy allows reuse
    "CKV_AWS_18": "MEDIUM",       # S3 access logging not enabled
    "CKV2_AWS_20": "MEDIUM",      # ALB deletion protection
    "CKV2_AWS_29": "MEDIUM",      # API GW WAF ACL
    "CKV2_AWS_30": "MEDIUM",      # API GW stage logging
    "CKV2_AWS_31": "MEDIUM",      # WAF2 logging configuration
    "CKV2_AWS_53": "MEDIUM",      # API GW throttling
    "CKV_AWS_59": "MEDIUM",       # GuardDuty not enabled
    "CKV2_AWS_60": "MEDIUM",      # RDS cluster IAM auth
    "CKV2_AWS_61": "MEDIUM",      # RDS backup plan
    "CKV_AWS_76": "MEDIUM",       # API Gateway access logging
    "CKV_AWS_117": "MEDIUM",      # Lambda VPC not configured
    "CKV_AWS_118": "MEDIUM",      # Lambda X-Ray tracing
    "CKV_AWS_119": "MEDIUM",      # DynamoDB CMK encryption
    "CKV_AWS_126": "MEDIUM",      # ECS task execution role check
    "CKV_AWS_129": "MEDIUM",      # RDS IAM database authentication
    "CKV_AWS_131": "MEDIUM",      # ALB drop invalid headers
    "CKV_AWS_144": "MEDIUM",      # S3 cross-region replication
    "CKV_AWS_150": "MEDIUM",      # ALB deletion protection
    "CKV_AWS_153": "MEDIUM",      # ELB cross-zone
    "CKV_AWS_157": "MEDIUM",      # RDS deletion protection
    "CKV_AWS_161": "MEDIUM",      # IAM permissions boundary
    "CKV_AWS_173": "MEDIUM",      # API Gateway WAF
    "CKV_AWS_224": "MEDIUM",      # ECS cluster logging / CMK in transit
    "CKV_AWS_229": "MEDIUM",      # MSK broker logging
    "CKV_AWS_230": "MEDIUM",      # ECS exec logging
    "CKV_AWS_231": "MEDIUM",      # ECS exec command disabled
    "CKV_AWS_237": "MEDIUM",      # ECS task CPU limits
    "CKV_AWS_290": "MEDIUM",      # API GW cache data encrypted
    "CKV_AWS_293": "MEDIUM",      # RDS cluster deletion protection
    "CKV_AWS_309": "MEDIUM",      # DynamoDB table encrypted with CMK
    "CKV_AWS_332": "MEDIUM",      # ECS Fargate latest platform version
    "CKV_AWS_333": "MEDIUM",      # Lambda CORS
    "CKV_AWS_341": "MEDIUM",      # ECS task memory limits
    "CKV_AWS_353": "MEDIUM",      # ECS exec logging
    "CKV_AWS_355": "MEDIUM",      # ECS Fargate platform version
    "CKV_AWS_378": "MEDIUM",      # DynamoDB PITR
    "CKV_AWS_382": "MEDIUM",      # Lambda uses latest runtime
    "CKV_TF_1": "MEDIUM",         # Terraform module source not pinned
    "CKV_TF_2": "MEDIUM",         # Terraform module registry source
    # --- LOW ---
    "CKV2_AWS_6": "LOW",          # VPC endpoint for S3
    "CKV2_AWS_62": "LOW",         # S3 event notifications
    "CKV2_AWS_64": "LOW",         # AWS org SCP
    "CKV_AWS_116": "LOW",         # Lambda DLQ configured
    "CKV_AWS_252": "LOW",         # CloudTrail SNS topic not defined
    "CKV_AWS_300": "LOW",         # VPC S3 endpoint
}


def severity_for(check_id: str) -> str:
    """Severity for a Checkov check ID, or UNKNOWN when unclassified."""
    return CHECKOV_SEVERITY.get(check_id, "UNKNOWN")
