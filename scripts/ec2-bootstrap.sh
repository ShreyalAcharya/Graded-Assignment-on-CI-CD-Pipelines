#!/bin/bash
# -----------------------------------------------------------------------------
# One-time EC2 setup. Paste into "Advanced details -> User data" when launching
# the instance, or run it once with sudo over SSH.
#   - installs and starts Docker (enabled on boot)
#   - lets the default login user run docker without sudo
#   - makes sure the AWS CLI is present (used to log in to ECR with the instance role)
# Supports Amazon Linux 2023 (recommended) and Ubuntu 22.04/24.04, x86_64.
# -----------------------------------------------------------------------------
set -euxo pipefail

# shellcheck source=/dev/null
. /etc/os-release

case "$ID" in
  amzn)
    dnf install -y docker
    systemctl enable --now docker
    usermod -aG docker ec2-user
    # AWS CLI v2, curl and python3 ship with Amazon Linux 2023
    ;;
  ubuntu)
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y docker.io curl unzip python3
    systemctl enable --now docker
    usermod -aG docker ubuntu
    if ! command -v aws >/dev/null 2>&1; then
      curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
      unzip -q /tmp/awscliv2.zip -d /tmp
      /tmp/aws/install
    fi
    ;;
  *)
    echo "Unsupported OS: $ID" >&2
    exit 1
    ;;
esac

docker --version
aws --version
