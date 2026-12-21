#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Deletes everything aws/setup-aws.sh created, so nothing keeps costing money
# after the assignment is graded. Run in AWS CloudShell from the repo root:
#   bash aws/teardown-aws.sh
# The GitHub OIDC provider is kept unless you pass --all (other repos may use it).
# -----------------------------------------------------------------------------
set -uo pipefail

REGION="${AWS_REGION:-ap-south-1}"
ECR_REPO="${ECR_REPO:-student-registration-app}"
NAME="${NAME:-student-app}"
GH_ROLE="github-actions-cicd-role"
EC2_ROLE="ec2-ecr-pull-role"
export AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

echo "This permanently deletes, in account $ACCOUNT_ID / $REGION:"
echo "  EC2 $NAME-ec2 (and its disk), Elastic IP $NAME-eip, security group $NAME-sg, key pair $NAME-key,"
echo "  ECR repository $ECR_REPO with ALL its images, IAM roles $GH_ROLE and $EC2_ROLE"
[ "${1:-}" = "--all" ] && echo "  and the GitHub OIDC identity provider"
read -r -p "Type DELETE to continue: " answer
[ "$answer" = "DELETE" ] || { echo "Cancelled."; exit 1; }

INSTANCE_ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values="$NAME-ec2" \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
ALLOC_ID=$(aws ec2 describe-addresses --filters Name=tag:Name,Values="$NAME-eip" --query 'Addresses[0].AllocationId' --output text)
if [ "$ALLOC_ID" != "None" ]; then
  ASSOC_ID=$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].AssociationId' --output text)
  [ "$ASSOC_ID" != "None" ] && aws ec2 disassociate-address --association-id "$ASSOC_ID"
  aws ec2 release-address --allocation-id "$ALLOC_ID" && echo "released Elastic IP"
fi
if [ "$INSTANCE_ID" != "None" ]; then
  aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null && echo "terminating $INSTANCE_ID ..."
  aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID" && echo "terminated"
fi
SG_ID=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$NAME-sg" --query 'SecurityGroups[0].GroupId' --output text)
[ "$SG_ID" != "None" ] && aws ec2 delete-security-group --group-id "$SG_ID" && echo "deleted $SG_ID"
aws ec2 delete-key-pair --key-name "$NAME-key" >/dev/null 2>&1 && echo "deleted key pair" && rm -f "$HOME/$NAME-key.pem"
aws ecr delete-repository --repository-name "$ECR_REPO" --force >/dev/null 2>&1 && echo "deleted ECR repository"

aws iam delete-role-policy --role-name "$GH_ROLE" --policy-name cicd-ecr-push-and-sg 2>/dev/null
aws iam delete-role --role-name "$GH_ROLE" 2>/dev/null && echo "deleted $GH_ROLE"
aws iam remove-role-from-instance-profile --instance-profile-name "$EC2_ROLE" --role-name "$EC2_ROLE" 2>/dev/null
aws iam delete-instance-profile --instance-profile-name "$EC2_ROLE" 2>/dev/null
for p in AmazonEC2ContainerRegistryReadOnly AmazonSSMManagedInstanceCore; do
  aws iam detach-role-policy --role-name "$EC2_ROLE" --policy-arn "arn:aws:iam::aws:policy/$p" 2>/dev/null
done
aws iam delete-role --role-name "$EC2_ROLE" 2>/dev/null && echo "deleted $EC2_ROLE"
if [ "${1:-}" = "--all" ]; then
  aws iam delete-open-id-connect-provider \
    --open-id-connect-provider-arn "arn:aws:iam::$ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com" \
    && echo "deleted GitHub OIDC provider"
fi
echo "Teardown finished."
