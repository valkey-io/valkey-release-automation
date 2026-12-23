# Overview
This repository automates all the post-release processes for a new Valkey version release. The tasks undertaken by this bot include building the official binaries and uploading them to the S3 bucket, updating the valkey-hashes repository, opening PRs on valkey-container and valkey-helm, updating the valkey-doc repository, updating valkey.io with a download page, and triggering compatible Valkey Bundle updates. For major/minor releases, a documentation PR is opened on valkey-doc. For patch releases, a lightweight git tag is created in valkey-doc pointing at the previous patch version's tag (docs are not versioned per patch, but tags are needed for reproducible builds). Helm updates are opened as drafts until the matching public container image exists.

Here is a diagram that depicts the automated release process: <br>
![alt text](documents/Diagram.png)

# Workflow
This automation is triggered upon the publication of a new release in the [Valkey repository](https://github.com/valkey-io/valkey). The `trigger-build-release.yml` workflow in the [Valkey repository](https://github.com/valkey-io/valkey) initiates the process by dispatching a payload containing the release `version` and target `environment`. Execution of this workflow requires a Personal Access Token (PAT), the configuration of which is outlined below. Upon invocation, the bot processes the payload and proceeds with the following operations: <br>
![alt text](documents/Workflow.png) <br>

# Authentication Setup

This guide describes the steps to set up authentication tokens required for the post-release tasks in Valkey.

## 1. Set up a PAT Token in GitHub Secrets
Create a Personal Access Token (PAT) with the following permissions:
- **Actions:** Read and Write (To trigger and interact with github actions)
- **Contents:** Read and Write (To access repository contents and modify them)
- **Metadata:** Read-only (To access repository metadata)
- **Pull Requests:** Read and Write (To create pull requests on other repositories)
- **Workflows:** Read and Write (To trigger workflows in the automated bot repository) <br>

Add this token as a secret in your repository (ex: `PAT_TOKEN`).

## 2. Set up the S3 Buckets and add Tokens on GitHub Secrets
### a. **Create 2 S3 Buckets:**  
- A production bucket: `valkey-s3-prod-bucket`
- A testing bucket: `valkey-s3-test-bucket`
### b. **Add Bucket Names as Secrets**  
- Create a secret named `AWS_TEST_BUCKET` with the value `valkey-s3-test-bucket`.
- Create a secret named `AWS_S3_BUCKET` with the value `valkey-s3-prod-bucket`.<br>
**Note:** These secret names have to be these exact values because they'll correspond to variables in the code.

## 3. Set up OIDC and IAM Role for GitHub Actions
### a. Create an Identity provider with OpenID Connect in AWS
- Go to the AWS IAM Console and select Identity Providers
- Click add provider and choose OpenID Connect
- Set the Provider URL: `https://token.actions.githubusercontent.com`
- Set the Audience: `sts.amazonaws.com`

### b. Create an IAM Role for GitHub Actions
- In the AWS IAM Console navigate to Roles and then select Create role.
- Select web identity as the trust entity type
- Choose the OIDC provider that we created.
 - Set the audience to `sts.amazonaws.com`.
- Edit the trust policy with:
    ```
    {
        "Version": "2012-10-17",
        "Statement": [
            {
                "Effect": "Allow",
                "Principal": {
                    "Federated": "arn:aws:iam::<aws_account_id>:oidc-provider/token.actions.githubusercontent.com"
                },
                "Action": "sts:AssumeRoleWithWebIdentity",
                "Condition": {
                    "StringLike": {
                        "token.actions.githubusercontent.com:sub": [
                            "repo:<owner>/valkey-release-automation:environment:release-aws"
                        ],
                        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
                    }
                }
            }
        ]
    }
    ```
**Note:** Remember to replace `<aws_account_id>` with your actual aws account id.

**Warning:** Keep the OIDC subject restricted to this repository's `release-aws` environment, which allows only the default branch. Production callers are refused from other refs.
### c. Create a secret named `AWS_ROLE_TO_ASSUME`
- The secret value for this token is the arn of the IAM role that you just created.

### d. Create an environment named `release-aws`
- Go to the repository Settings, then Environments, and create an environment named exactly `release-aws`.
- Under **Deployment branches and tags**, choose **Selected branches and tags** and add only the default branch. Prevent admin bypass. Do not add required reviewers.
- Every job that assumes the AWS role declares this environment, so the role's trust policy can name it. It limits the role to the default branch and adds no approval; `release-publish` below stays the only approval gate.

## 4. Provision the release-publish Protected Environment
The release path's production writes are gated behind a GitHub protected environment named `release-publish`. Without it, the gate job approves automatically and provides no protection. Standalone `workflow_dispatch` publications are a deliberate exception, described below.
- Go to the repository Settings, then Environments, and create an environment named exactly `release-publish`.
- Enable **Required reviewers** and add at least one release maintainer (up to six reviewers are allowed).
- Enable **Prevent self-review** so the person dispatching a production run cannot approve their own deployment.
- This environment gates the `prod-approval` job on **every** production invocation of `build-release.yml` (including `repository_dispatch`). Called subworkflows consume the already-approved release path and do not ask again. Standalone `workflow_dispatch` runs of `packages.yml` and `update-try-valkey.yml` proceed on the dispatcher's authority without a deployment approval; release-candidate versions are refused on that path in code, and every production-writing job requires `refs/heads/main`, so a branch carrying an edited publish step cannot write production.
- Prevent admin bypass and restrict deployment branches to the exact default branch. A contents-write token can create `repository_dispatch` events, so their payload is never treated as production authorization.
- Every production build resolves the published Valkey tag to a full
  lowercase 40-character commit SHA. An explicitly supplied `source_sha` must
  match that tag; the normal Valkey release event may omit it.
