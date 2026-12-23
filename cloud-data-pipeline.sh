#!/usr/bin/env bash
# ==============================================================================
# Project:  AWS Cloud Data Platform Provisioning & Kubernetes Workload
# Author:   Piotr Wojtasinski (https://github.com/PioWojGit)
# Stack:    AWS CLI, Amazon S3, DynamoDB, RDS (Oracle SE2), EKS, kubectl
# Source:   Core requirements and baseline lab scripts originate from the
#           Cloud Computing course at SGH Warsaw School of Economics (Big Data).
#           Refactored into a modular, environment-agnostic CLI with
#           anonymized defaults and FinOps teardown automation.
# ==============================================================================
set -euo pipefail

# --- Configuration (Override via environment variables) -----------------------
readonly AWS_REGION="${AWS_REGION:-us-east-1}"
readonly PROJECT_PREFIX="${PROJECT_PREFIX:-data-platform}"
readonly ENV="${ENV:-dev}"
readonly ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
readonly IAM_ROLE_ARN="${IAM_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/LabRole}"

# Resource identifiers
readonly S3_BUCKET="${PROJECT_PREFIX}-static-portal-${ENV}-${ACCOUNT_ID}"
readonly DYNAMO_TABLE="${PROJECT_PREFIX}-events-${ENV}"
readonly RDS_INSTANCE_ID="${PROJECT_PREFIX}-oracle-${ENV}"
readonly RDS_MASTER_USER="${RDS_MASTER_USER:-admin}"
readonly RDS_MASTER_PASSWORD="${RDS_MASTER_PASSWORD:-}" # Set via env var in runtime
readonly EKS_CLUSTER_NAME="${PROJECT_PREFIX}-eks-${ENV}"
readonly EKS_NODEGROUP_NAME="${PROJECT_PREFIX}-workers-${ENV}"
readonly EKS_NODE_TYPE="${EKS_NODE_TYPE:-t3.small}"

# --- Logging Helpers ----------------------------------------------------------
log_info()  { printf "\033[1;34m[INFO]\033[0m  %s\n" "$*"; }
log_warn()  { printf "\033[1;33m[WARN]\033[0m  %s\n" "$*"; }
log_error() { printf "\033[1;31m[ERROR]\033[0m %s\n" "$*" >&2; }

# --- Module 1: Object Storage & Static Web Hosting (Amazon S3) ----------------
deploy_storage() {
  log_info "Provisioning S3 bucket: ${S3_BUCKET}"
  aws s3 mb "s3://${S3_BUCKET}" --region "${AWS_REGION}"

  aws s3api put-public-access-block \
    --bucket "${S3_BUCKET}" \
    --public-access-block-configuration \
      "BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false"

  aws s3 website "s3://${S3_BUCKET}/" --index-document index.html
  log_info "S3 static hosting enabled on ${S3_BUCKET}"
}

# --- Module 2: Serverless NoSQL Layer (Amazon DynamoDB) -----------------------
deploy_nosql() {
  log_info "Provisioning DynamoDB table (PAY_PER_REQUEST): ${DYNAMO_TABLE}"
  aws dynamodb create-table \
    --table-name "${DYNAMO_TABLE}" \
    --attribute-definitions AttributeName=id,AttributeType=S \
    --key-schema AttributeName=id,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --region "${AWS_REGION}" \
    --no-cli-pager
  aws dynamodb wait table-exists --table-name "${DYNAMO_TABLE}" --region "${AWS_REGION}"
  log_info "DynamoDB table ${DYNAMO_TABLE} is ACTIVE"
}

# --- Module 3: Relational Database Layer (Amazon RDS Oracle SE2) --------------
deploy_rds() {
  if [[ -z "${RDS_MASTER_PASSWORD}" ]]; then
    log_error "RDS_MASTER_PASSWORD environment variable is not set. Aborting."
    exit 1
  fi

  log_info "Provisioning RDS Oracle SE2 instance: ${RDS_INSTANCE_ID}"
  aws rds create-db-instance \
    --db-instance-identifier "${RDS_INSTANCE_ID}" \
    --db-instance-class db.t3.small \
    --engine oracle-se2 \
    --master-username "${RDS_MASTER_USER}" \
    --master-user-password "${RDS_MASTER_PASSWORD}" \
    --allocated-storage 20 \
    --publicly-accessible \
    --region "${AWS_REGION}" \
    --no-cli-pager

  log_info "Waiting for RDS instance to become available (10-15 min)..."
  aws rds wait db-instance-available \
    --db-instance-identifier "${RDS_INSTANCE_ID}" \
    --region "${AWS_REGION}"
  log_info "RDS instance ${RDS_INSTANCE_ID} is AVAILABLE"
}

# --- Module 4: Kubernetes Cluster & Ingress (Amazon EKS + ELB) ----------------
# Note: Directly invokes AWS EKS CLI using a pre-provisioned IAM role instead
# of eksctl to remain compatible with strict IAM boundaries (no iam:CreateRole).
get_eks_subnets() {
  # Exclude us-east-1e (unsupported by EKS control plane in us-east-1)
  aws ec2 describe-subnets \
    --region "${AWS_REGION}" \
    --filters "Name=default-for-az,Values=true" \
    --query "Subnets[?AvailabilityZone!='us-east-1e'].SubnetId" \
    --output text
}

deploy_eks() {
  local subnets_csv subnets_spaces
  subnets_csv="$(get_eks_subnets | tr '\t' ',')"
  subnets_spaces="$(get_eks_subnets | tr '\t' ' ')"

  log_info "Creating EKS control plane: ${EKS_CLUSTER_NAME} (subnets: ${subnets_csv})"
  aws eks create-cluster \
    --name "${EKS_CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --role-arn "${IAM_ROLE_ARN}" \
    --resources-vpc-config "subnetIds=${subnets_csv}" \
    --no-cli-pager

  log_info "Waiting for EKS control plane to become ACTIVE..."
  aws eks wait cluster-active --name "${EKS_CLUSTER_NAME}" --region "${AWS_REGION}"
  aws eks update-kubeconfig --name "${EKS_CLUSTER_NAME}" --region "${AWS_REGION}"

  log_info "Creating managed node group: ${EKS_NODEGROUP_NAME} (${EKS_NODE_TYPE})"
  # shellcheck disable=SC2086
  aws eks create-nodegroup \
    --cluster-name "${EKS_CLUSTER_NAME}" \
    --nodegroup-name "${EKS_NODEGROUP_NAME}" \
    --node-role "${IAM_ROLE_ARN}" \
    --subnets ${subnets_spaces} \
    --instance-types "${EKS_NODE_TYPE}" \
    --scaling-config minSize=1,maxSize=1,desiredSize=1 \
    --region "${AWS_REGION}" \
    --no-cli-pager

  log_info "Waiting for node group to join cluster..."
  aws eks wait nodegroup-active \
    --cluster-name "${EKS_CLUSTER_NAME}" \
    --nodegroup-name "${EKS_NODEGROUP_NAME}" \
    --region "${AWS_REGION}"

  log_info "Deploying containerized Nginx workload & LoadBalancer Service..."
  kubectl get nodes
  kubectl create deployment nginx --image=nginx --dry-run=client -o yaml | kubectl apply -f -
  kubectl expose deployment nginx --type=LoadBalancer --port=80 --target-port=80
  kubectl get service nginx
}

# --- Module 5: FinOps Audit & Safe Teardown -----------------------------------
audit_resources() {
  log_info "=== Active Billable Resources Audit (${AWS_REGION}) ==="
  printf "EKS Clusters:   "; aws eks list-clusters --region "${AWS_REGION}" --output text || true
  printf "RDS Instances:  "; aws rds describe-db-instances --region "${AWS_REGION}" --query "DBInstances[].DBInstanceIdentifier" --output text || true
  printf "LoadBalancers:  "; aws elb describe-load-balancers --region "${AWS_REGION}" --query "LoadBalancerDescriptions[].LoadBalancerName" --output text || true
}

destroy_eks() {
  log_warn "Tearing down Kubernetes Service, NodeGroup, and EKS Cluster..."
  kubectl delete service nginx --ignore-not-found=true || true

  aws eks delete-nodegroup \
    --cluster-name "${EKS_CLUSTER_NAME}" \
    --nodegroup-name "${EKS_NODEGROUP_NAME}" \
    --region "${AWS_REGION}" \
    --no-cli-pager || true

  aws eks wait nodegroup-deleted \
    --cluster-name "${EKS_CLUSTER_NAME}" \
    --nodegroup-name "${EKS_NODEGROUP_NAME}" \
    --region "${AWS_REGION}" || true

  aws eks delete-cluster \
    --name "${EKS_CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --no-cli-pager || true
}

destroy_rds() {
  log_warn "Deleting RDS instance (skip final snapshot): ${RDS_INSTANCE_ID}"
  aws rds delete-db-instance \
    --db-instance-identifier "${RDS_INSTANCE_ID}" \
    --skip-final-snapshot \
    --region "${AWS_REGION}" \
    --no-cli-pager || true
}

# --- CLI Entrypoint -----------------------------------------------------------
usage() {
  cat <<EOF
Usage: $(basename "$0") <command>

Commands:
  deploy-storage   Provision S3 bucket with static website hosting
  deploy-nosql     Provision DynamoDB table (on-demand billing)
  deploy-rds       Provision RDS Oracle SE2 instance (requires RDS_MASTER_PASSWORD)
  deploy-eks       Provision EKS cluster, EC2 node group, and Nginx LoadBalancer
  audit            List active billable EKS, RDS, and ELB resources
  destroy-eks      Safely tear down Service -> NodeGroup -> EKS Cluster
  destroy-rds      Delete RDS instance without final snapshot
EOF
}

main() {
  local action="${1:-}"
  case "${action}" in
    deploy-storage) deploy_storage ;;
    deploy-nosql)   deploy_nosql ;;
    deploy-rds)     deploy_rds ;;
    deploy-eks)     deploy_eks ;;
    audit)          audit_resources ;;
    destroy-eks)    destroy_eks ;;
    destroy-rds)    destroy_rds ;;
    *)              usage; exit 1 ;;
  esac
}

main "$@"