
# AWS Cloud Data Platform & EKS Provisioning

Modular Bash automation for provisioning, auditing, and safely decommissioning a multi-service cloud data platform on **AWS**.

> *Attribution & Context:* Core architecture concepts, problem statements, and baseline scripts originate from my **Cloud Computing** coursework at **SGH Warsaw School of Economics** (MSc in Data Analysis – Big Data). The scripts were refactored, anonymized, and consolidated into a single reusable CLI with modular functions, strict error handling, and FinOps lifecycle management.

## Architecture Overview

| Layer | AWS Service | Key Implementation Details |
| :--- | :--- | :--- |
| **Object Storage** | Amazon S3 | Automated bucket provisioning with static website hosting and explicit public-access configuration. |
| **NoSQL Store** | Amazon DynamoDB | Serverless key-value table using `PAY_PER_REQUEST` billing mode. |
| **Relational DB** | Amazon RDS (Oracle SE2) | Managed `db.t3.small` instance provisioning with environment-variable secret injection and safe teardown. |
| **Compute & Orchestration** | Amazon EKS + ELB | Control plane and EC2 (`t3.small`) worker node provisioning via AWS CLI using pre-provisioned IAM roles, deploying an Nginx workload exposed via `LoadBalancer`. |
| **FinOps / Audit** | AWS CLI | Automated detection of active billable resources (EKS, RDS, Classic ELB) and ordered teardown (`Service -> NodeGroup -> Cluster`). |

## Usage

```bash
chmod +x cloud_infra_pipeline.sh

# Audit active billable resources
./cloud_infra_pipeline.sh audit

# Provision specific layers
./cloud_infra_pipeline.sh deploy-storage
./cloud_infra_pipeline.sh deploy-nosql
RDS_MASTER_PASSWORD="YourStrongPassword!" ./cloud_infra_pipeline.sh deploy-rds
./cloud_infra_pipeline.sh deploy-eks

# Safely tear down high-cost infrastructure
./cloud_infra_pipeline.sh destroy-eks
./cloud_infra_pipeline.sh destroy-rds
```