#!/bin/bash
# Deploys aws/habit-tracker.yaml with CloudFormation.
#   bash aws/deploy.sh floci     -> to Floci on this machine (http://localhost:4566), for testing
#   bash aws/deploy.sh aws       -> to the AWS account of your current AWS CLI profile (costs money!)
# Optional: ALERT_EMAIL=you@example.com  GOOGLE_CLIENT_ID=...  GOOGLE_CLIENT_SECRET=...  ADMIN_EMAIL=...
set -euo pipefail
export MSYS_NO_PATHCONV=1 AWS_PAGER=""
cd "$(dirname "$0")"

TARGET=${1:-}
STACK=${STACK:-habit-tracker}
export AWS_REGION=us-east-1          # CloudFront's WAF ACL must be created in us-east-1

case "$TARGET" in
  floci)
    export AWS_ENDPOINT_URL=${AWS_ENDPOINT_URL:-http://localhost:4566} AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
    AMI=$(aws ec2 describe-images --filters "Name=name,Values=al2023-ami-*-x86_64" --query 'Images[0].ImageId' --output text) ;;
  aws)
    unset AWS_ENDPOINT_URL
    AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --query Parameter.Value --output text) ;;
  *) echo "usage: bash aws/deploy.sh floci|aws"; exit 1 ;;
esac
echo "target: $TARGET   account: $(aws sts get-caller-identity --query Account --output text)   ami: $AMI"

# The origin secret is created once and then reused (CloudFront, API Gateway and the load balancer must agree).
if aws cloudformation describe-stacks --stack-name "$STACK" >/dev/null 2>&1; then
  SECRET_PARAM="ParameterKey=OriginSecret,UsePreviousValue=true"
  ACTION=update-stack
else
  SECRET_PARAM="ParameterKey=OriginSecret,ParameterValue=$(openssl rand -hex 32)"
  ACTION=create-stack
fi

PARAMS=(
  "ParameterKey=AmiId,ParameterValue=$AMI"
  "ParameterKey=AdminEmail,ParameterValue=${ADMIN_EMAIL:-admin@example.com}"
  "ParameterKey=AlertEmail,ParameterValue=${ALERT_EMAIL:-}"
  "ParameterKey=GoogleClientId,ParameterValue=${GOOGLE_CLIENT_ID:-}"
  "ParameterKey=GoogleClientSecret,ParameterValue=${GOOGLE_CLIENT_SECRET:-}"
  "$SECRET_PARAM"
)

echo "$ACTION $STACK ..."
if ! OUT=$(aws cloudformation $ACTION --stack-name "$STACK" --template-body file://habit-tracker.yaml \
      --capabilities CAPABILITY_NAMED_IAM --parameters "${PARAMS[@]}" 2>&1); then
  if [[ $OUT == *"No updates are to be performed"* ]]; then echo "nothing changed"; exit 0; fi
  echo "$OUT"; exit 1
fi

while :; do
  STATUS=$(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text)
  case "$STATUS" in
    *_COMPLETE) [[ $STATUS == *ROLLBACK* ]] && break; echo "status: $STATUS"; break ;;
    *_FAILED) break ;;
  esac
  sleep 5
done
if [[ $STATUS != CREATE_COMPLETE && $STATUS != UPDATE_COMPLETE ]]; then
  echo "status: $STATUS. What failed:"
  aws cloudformation describe-stack-events --stack-name "$STACK" \
    --query 'StackEvents[?contains(ResourceStatus,`FAILED`)].[LogicalResourceId,ResourceStatusReason]' --output text | head -20
  exit 1
fi
aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output text
echo "Next: bash aws/push-images.sh $TARGET   (puts the five images in ECR), then bash aws/verify.sh $TARGET"
