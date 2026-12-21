#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# One-shot, re-runnable AWS setup for the CI/CD assignment.
#
# Run it in AWS CloudShell (it uses the signed-in console user's permissions):
#   git clone https://github.com/ShreyalAcharya/Graded-Assignment-on-CI-CD-Pipelines.git
#   cd Graded-Assignment-on-CI-CD-Pipelines && bash aws/setup-aws.sh
#
# Creates (all tagged Project=cicd-assignment; remove with aws/teardown-aws.sh):
#   - ECR repository            student-registration-app (scan on push, keep last 30 images)
#   - GitHub OIDC provider      token.actions.githubusercontent.com (keyless login for Actions)
#   - IAM role for the pipeline github-actions-cicd-role: push to this ECR repo + edit this SG only
#   - IAM role for EC2          ec2-ecr-pull-role: AmazonEC2ContainerRegistryReadOnly (+ SSM for console access)
#   - Security group            student-app-sg: tcp/5000 public; tcp/22 NOT public (pipeline opens it per run)
#   - Key pair                  student-app-key (private key saved to ~/student-app-key.pem in CloudShell)
#   - EC2 instance              student-app-ec2: Amazon Linux 2023 x86_64, free-tier type, Docker via user data
#   - Elastic IP                student-app-eip (stable EC2_HOST)
# Prints the values to put in GitHub Secrets at the end.
#
# Optional overrides: AWS_REGION, GITHUB_REPO, ECR_REPO, NAME, MY_IP (adds SSH from MY_IP/32)
# -----------------------------------------------------------------------------
set -euo pipefail

REGION="${AWS_REGION:-ap-south-1}"
GITHUB_REPO="${GITHUB_REPO:-ShreyalAcharya/Graded-Assignment-on-CI-CD-Pipelines}"
ECR_REPO="${ECR_REPO:-student-registration-app}"
NAME="${NAME:-student-app}"
GH_ROLE="github-actions-cicd-role"
EC2_ROLE="ec2-ecr-pull-role"
TAG_SPEC="{Key=Project,Value=cicd-assignment}"
export AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_DATA="$SCRIPT_DIR/../scripts/ec2-bootstrap.sh"
KEY_FILE="$HOME/$NAME-key.pem"

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
none() { [ -z "$1" ] || [ "$1" = "None" ] || [ "$1" = "null" ]; }

[ -f "$USER_DATA" ] || die "Run this from the repository root (needs scripts/ec2-bootstrap.sh)"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
say "Account $ACCOUNT_ID, region $REGION, GitHub repo $GITHUB_REPO"

# ---------------------------------------------------------------- 1. ECR
say "1/8 ECR repository: $ECR_REPO"
if ! aws ecr describe-repositories --repository-names "$ECR_REPO" >/dev/null 2>&1; then
  aws ecr create-repository --repository-name "$ECR_REPO" \
    --image-scanning-configuration scanOnPush=true --tags Key=Project,Value=cicd-assignment >/dev/null
  echo "created"
else
  echo "already exists"
fi
aws ecr put-lifecycle-policy --repository-name "$ECR_REPO" --lifecycle-policy-text '{"rules":[{"rulePriority":1,"description":"keep last 30 images","selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":30},"action":{"type":"expire"}}]}' >/dev/null

# ---------------------------------------------------------------- 2. Security group
say "2/8 Security group: $NAME-sg"
VPC_ID=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
none "$VPC_ID" && die "No default VPC in $REGION - create one (VPC console > Actions > Create default VPC)"
SG_ID=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$NAME-sg" Name=vpc-id,Values="$VPC_ID" \
          --query 'SecurityGroups[0].GroupId' --output text)
if none "$SG_ID"; then
  SG_ID=$(aws ec2 create-security-group --group-name "$NAME-sg" --vpc-id "$VPC_ID" \
            --description "Student app: 5000 public; 22 opened per pipeline run for the runner IP only" \
            --tag-specifications "ResourceType=security-group,Tags=[$TAG_SPEC,{Key=Name,Value=$NAME-sg}]" \
            --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
    --ip-permissions 'IpProtocol=tcp,FromPort=5000,ToPort=5000,IpRanges=[{CidrIp=0.0.0.0/0,Description=Public app endpoint}]' >/dev/null
  echo "created $SG_ID (tcp/5000 from 0.0.0.0/0)"
else
  echo "already exists: $SG_ID"
fi
if [ -n "${MY_IP:-}" ]; then
  aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
    --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$MY_IP/32,Description=Admin SSH}]" >/dev/null 2>&1 \
    && echo "allowed SSH from $MY_IP/32" || echo "SSH rule for $MY_IP already present"
fi

# ---------------------------------------------------------------- 3. GitHub OIDC provider
say "3/8 GitHub OIDC identity provider"
OIDC_ARN="arn:aws:iam::$ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com"
if ! aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" >/dev/null 2>&1; then
  aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 \
    --tags Key=Project,Value=cicd-assignment >/dev/null
  echo "created"
else
  aws iam add-client-id-to-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" \
    --client-id sts.amazonaws.com >/dev/null 2>&1 || true
  echo "already exists"
fi

# ---------------------------------------------------------------- 4. Pipeline role
say "4/8 IAM role for GitHub Actions: $GH_ROLE"
# GitHub's OIDC "sub" claim: repos created after 2026-07-15 use the immutable format
#   repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main
# older repos use repo:OWNER/REPO:ref:refs/heads/main. Trust both (exact match, main branch only).
if [ -z "${GITHUB_REPO_ID:-}" ] || [ -z "${GITHUB_OWNER_ID:-}" ]; then
  REPO_JSON=$(curl -fsS "https://api.github.com/repos/$GITHUB_REPO") \
    || die "Cannot read https://api.github.com/repos/$GITHUB_REPO (private repo? set GITHUB_REPO_ID and GITHUB_OWNER_ID)"
  GITHUB_REPO_ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$REPO_JSON")
  GITHUB_OWNER_ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["owner"]["id"])' <<<"$REPO_JSON")
fi
SUB_CLASSIC="repo:$GITHUB_REPO:ref:refs/heads/main"
SUB_IMMUTABLE="repo:${GITHUB_REPO%%/*}@$GITHUB_OWNER_ID/${GITHUB_REPO#*/}@$GITHUB_REPO_ID:ref:refs/heads/main"
echo "trusting: $SUB_CLASSIC"
echo "     and: $SUB_IMMUTABLE"
TRUST=$(cat <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Federated":"$OIDC_ARN"},
 "Action":"sts:AssumeRoleWithWebIdentity","Condition":{
  "StringEquals":{"token.actions.githubusercontent.com:aud":"sts.amazonaws.com",
                  "token.actions.githubusercontent.com:sub":["$SUB_CLASSIC","$SUB_IMMUTABLE"]}}}]}
EOF
)
PERMS=$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"EcrLogin","Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"},
 {"Sid":"EcrPushToThisRepositoryOnly","Effect":"Allow","Action":["ecr:BatchCheckLayerAvailability",
   "ecr:InitiateLayerUpload","ecr:UploadLayerPart","ecr:CompleteLayerUpload","ecr:PutImage",
   "ecr:BatchGetImage","ecr:GetDownloadUrlForLayer","ecr:DescribeRepositories","ecr:DescribeImages"],
  "Resource":"arn:aws:ecr:$REGION:$ACCOUNT_ID:repository/$ECR_REPO"},
 {"Sid":"OpenSshForTheRunnerDuringDeployOnly","Effect":"Allow","Action":["ec2:AuthorizeSecurityGroupIngress",
   "ec2:RevokeSecurityGroupIngress"],"Resource":"arn:aws:ec2:$REGION:$ACCOUNT_ID:security-group/$SG_ID"}]}
EOF
)
if ! aws iam get-role --role-name "$GH_ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$GH_ROLE" --assume-role-policy-document "$TRUST" \
    --description "Assumed by GitHub Actions ($GITHUB_REPO, main) to push to ECR and deploy" \
    --tags Key=Project,Value=cicd-assignment >/dev/null
  echo "created"
else
  aws iam update-assume-role-policy --role-name "$GH_ROLE" --policy-document "$TRUST"
  echo "already exists (trust policy refreshed)"
fi
aws iam put-role-policy --role-name "$GH_ROLE" --policy-name cicd-ecr-push-and-sg --policy-document "$PERMS"
GH_ROLE_ARN=$(aws iam get-role --role-name "$GH_ROLE" --query Role.Arn --output text)

# ---------------------------------------------------------------- 5. EC2 role
say "5/8 IAM role + instance profile for EC2: $EC2_ROLE"
if ! aws iam get-role --role-name "$EC2_ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$EC2_ROLE" --description "EC2 pulls images from ECR" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --tags Key=Project,Value=cicd-assignment >/dev/null
  echo "created role"
fi
aws iam attach-role-policy --role-name "$EC2_ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly
aws iam attach-role-policy --role-name "$EC2_ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
if ! aws iam get-instance-profile --instance-profile-name "$EC2_ROLE" >/dev/null 2>&1; then
  aws iam create-instance-profile --instance-profile-name "$EC2_ROLE" >/dev/null
  aws iam add-role-to-instance-profile --instance-profile-name "$EC2_ROLE" --role-name "$EC2_ROLE"
  echo "created instance profile (waiting for IAM to propagate)"
  sleep 15
fi

# ---------------------------------------------------------------- 6. Key pair
say "6/8 Key pair: $NAME-key"
if ! aws ec2 describe-key-pairs --key-names "$NAME-key" >/dev/null 2>&1; then
  ( umask 077; aws ec2 create-key-pair --key-name "$NAME-key" --key-type ed25519 \
      --tag-specifications "ResourceType=key-pair,Tags=[$TAG_SPEC]" \
      --query KeyMaterial --output text > "$KEY_FILE" )
  chmod 400 "$KEY_FILE"
  echo "created; private key saved to $KEY_FILE"
elif [ -f "$KEY_FILE" ]; then
  echo "already exists; private key at $KEY_FILE"
else
  die "Key pair $NAME-key exists but $KEY_FILE is missing. Delete the key pair (and instance) or use NAME=<new-name>."
fi

# ---------------------------------------------------------------- 7. EC2 instance
say "7/8 EC2 instance: $NAME-ec2"
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values="$NAME-ec2" Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
if none "$INSTANCE_ID"; then
  AMI_ID=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
             --query Parameter.Value --output text)
  INSTANCE_TYPE=""
  for t in t3.micro t2.micro; do
    if [ "$(aws ec2 describe-instance-types --instance-types "$t" --query 'InstanceTypes[0].FreeTierEligible' --output text 2>/dev/null)" = "True" ]; then
      INSTANCE_TYPE="$t"; break
    fi
  done
  if [ -z "$INSTANCE_TYPE" ]; then INSTANCE_TYPE="t3.micro"; echo "note: no free-tier micro type reported; using t3.micro"; fi
  echo "AMI $AMI_ID, type $INSTANCE_TYPE"
  for attempt in 1 2 3 4 5 6; do
    if INSTANCE_ID=$(aws ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
        --key-name "$NAME-key" --security-group-ids "$SG_ID" --iam-instance-profile Name="$EC2_ROLE" \
        --user-data "file://$USER_DATA" \
        --metadata-options HttpTokens=required,HttpEndpoint=enabled \
        --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=16,VolumeType=gp3,DeleteOnTermination=true}' \
        --tag-specifications "ResourceType=instance,Tags=[$TAG_SPEC,{Key=Name,Value=$NAME-ec2}]" \
                             "ResourceType=volume,Tags=[$TAG_SPEC,{Key=Name,Value=$NAME-ec2}]" \
        --query 'Instances[0].InstanceId' --output text 2>/tmp/run-err.txt); then
      break
    fi
    grep -q "instance profile" /tmp/run-err.txt || { cat /tmp/run-err.txt; die "run-instances failed"; }
    echo "instance profile not visible yet, retrying ($attempt/6)"; sleep 10
  done
  none "$INSTANCE_ID" && die "could not launch the instance"
  echo "launched $INSTANCE_ID, waiting until it is running"
else
  echo "already exists: $INSTANCE_ID"
  aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null 2>&1 || true
fi
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"

# ---------------------------------------------------------------- 8. Elastic IP
say "8/8 Elastic IP: $NAME-eip"
ALLOC_ID=$(aws ec2 describe-addresses --filters Name=tag:Name,Values="$NAME-eip" --query 'Addresses[0].AllocationId' --output text)
if none "$ALLOC_ID"; then
  ALLOC_ID=$(aws ec2 allocate-address --domain vpc \
               --tag-specifications "ResourceType=elastic-ip,Tags=[$TAG_SPEC,{Key=Name,Value=$NAME-eip}]" \
               --query AllocationId --output text)
fi
aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$ALLOC_ID" --allow-reassociation >/dev/null
PUBLIC_IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].PublicIp' --output text)
echo "$PUBLIC_IP -> $INSTANCE_ID"

# ---------------------------------------------------------------- check bootstrap (best effort, via SSM)
say "Checking that Docker is installed on the instance (can take ~2-3 minutes after launch)"
ok=0
for _ in $(seq 1 36); do
  if [ "$(aws ssm describe-instance-information --filters Key=InstanceIds,Values="$INSTANCE_ID" \
          --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)" = "Online" ]; then
    CMD_ID=$(aws ssm send-command --instance-ids "$INSTANCE_ID" --document-name AWS-RunShellScript \
      --parameters 'commands=["cloud-init status --wait >/dev/null 2>&1 || true","docker --version","systemctl is-active docker","aws --version"]' \
      --query Command.CommandId --output text)
    sleep 5
    aws ssm wait command-executed --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" 2>/dev/null || true
    aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
      --query StandardOutputContent --output text && ok=1
    break
  fi
  sleep 5
done
[ "$ok" = 1 ] || echo "(could not confirm yet - check later with: Systems Manager > Session Manager, or SSH)"

# ---------------------------------------------------------------- summary
cat <<EOF

=====================================================================
 AWS setup complete. Add these in GitHub -> Settings -> Secrets and
 variables -> Actions  (repository: $GITHUB_REPO)
=====================================================================
 Secrets:
   AWS_ROLE_ARN           $GH_ROLE_ARN
   EC2_HOST               $PUBLIC_IP
   EC2_USER               ec2-user
   EC2_SECURITY_GROUP_ID  $SG_ID
   EC2_SSH_KEY            contents of $KEY_FILE
                          (CloudShell: Actions > Download file > $KEY_FILE)
 Variables:
   AWS_REGION             $REGION
   ECR_REPOSITORY         $ECR_REPO

 App URL once deployed:   http://$PUBLIC_IP:5000/
 Instance:                $INSTANCE_ID
=====================================================================
EOF
