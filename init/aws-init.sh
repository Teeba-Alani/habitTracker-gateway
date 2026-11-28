#!/bin/sh
# One-shot job (docker compose service "aws-init"): creates the AWS resources the stack needs in Floci and
# writes the Cognito ids to /config/cognito.env for the gateway. Safe to run again: it reuses what exists.
# The local stack also provisions Service A's 5xx alarm and its SNS action.
set -eu

echo "Waiting for Floci..."
i=0
until aws sts get-caller-identity >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -gt 60 ] && { echo "Floci did not start"; exit 1; }
  sleep 2
done

# --- Cognito (gateway): user pool, web client, admin group ---
POOL_NAME=habit-tracker-users
CLIENT_NAME=habit-tracker-web
POOL_ID=$(aws cognito-idp list-user-pools --max-results 60 --query "UserPools[?Name=='$POOL_NAME'].Id | [0]" --output text)
if [ -z "$POOL_ID" ] || [ "$POOL_ID" = "None" ]; then
  POOL_ID=$(aws cognito-idp create-user-pool --pool-name "$POOL_NAME" --username-attributes email \
    --policies 'PasswordPolicy={MinimumLength=10,RequireUppercase=false,RequireLowercase=false,RequireNumbers=true,RequireSymbols=false}' \
    --query UserPool.Id --output text)
fi
CLIENT_ID=$(aws cognito-idp list-user-pool-clients --user-pool-id "$POOL_ID" --max-results 60 \
  --query "UserPoolClients[?ClientName=='$CLIENT_NAME'].ClientId | [0]" --output text)
if [ -z "$CLIENT_ID" ] || [ "$CLIENT_ID" = "None" ]; then
  CLIENT_ID=$(aws cognito-idp create-user-pool-client --user-pool-id "$POOL_ID" --client-name "$CLIENT_NAME" \
    --explicit-auth-flows ALLOW_USER_PASSWORD_AUTH ALLOW_REFRESH_TOKEN_AUTH \
    --access-token-validity 1 --token-validity-units AccessToken=hours \
    --query UserPoolClient.ClientId --output text)
fi
aws cognito-idp get-group --user-pool-id "$POOL_ID" --group-name admin >/dev/null 2>&1 || \
  aws cognito-idp create-group --user-pool-id "$POOL_ID" --group-name admin --description "Platform administrators" >/dev/null
printf 'export COGNITO_USER_POOL_ID=%s\nexport COGNITO_CLIENT_ID=%s\n' "$POOL_ID" "$CLIENT_ID" > /config/cognito.env
echo "cognito ready: pool $POOL_ID, client $CLIENT_ID, group admin"

# --- KMS (service-c): key that encrypts users' Google refresh tokens ---
if ! aws kms describe-key --key-id alias/time-service-google-tokens >/dev/null 2>&1; then
  KEY_ID=$(aws kms create-key --description "time-service: Google refresh tokens" --query KeyMetadata.KeyId --output text)
  aws kms create-alias --alias-name alias/time-service-google-tokens --target-key-id "$KEY_ID"
fi
echo "kms ready: alias/time-service-google-tokens"

# --- S3 (service-c): private backup bucket ---
aws s3api head-bucket --bucket time-service-backups >/dev/null 2>&1 || aws s3api create-bucket --bucket time-service-backups >/dev/null
aws s3api put-public-access-block --bucket time-service-backups --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true >/dev/null
echo "s3 ready: time-service-backups"

# --- CloudWatch: one log group per service, kept 14 days ---
for GROUP in /habit-tracker/gateway /habit-tracker/habits-service /habit-tracker/streaks-service /habit-tracker/time-service; do
  if [ -z "$(aws logs describe-log-groups --log-group-name-prefix "$GROUP" --query "logGroups[?logGroupName=='$GROUP'].logGroupName" --output text)" ]; then
    aws logs create-log-group --log-group-name "$GROUP"
  fi
  aws logs put-retention-policy --log-group-name "$GROUP" --retention-in-days 14
done
echo "cloudwatch ready: 4 log groups"

# --- Service A: publish an alert after five HTTP 5xx responses in five minutes ---
ALERT_TOPIC_ARN=$(aws sns create-topic --name habit-tracker-alerts --query TopicArn --output text)
aws logs put-metric-filter --log-group-name /habit-tracker/habits-service \
  --filter-name habits-service-5xx \
  --filter-pattern '{ $.event = "http_request" && $.status >= 500 && $.status < 600 }' \
  --metric-transformations 'metricName=ServiceA5xx,metricNamespace=HabitTracker/ServiceA,metricValue=1,unit=Count'
aws cloudwatch put-metric-alarm --alarm-name habit-tracker-habits-service-5xx \
  --alarm-description 'Service A returned at least five HTTP 5xx responses in a five-minute period.' \
  --namespace HabitTracker/ServiceA --metric-name ServiceA5xx --statistic Sum --period 300 \
  --evaluation-periods 1 --threshold 5 --comparison-operator GreaterThanOrEqualToThreshold \
  --treat-missing-data notBreaching --alarm-actions "$ALERT_TOPIC_ARN"
echo "cloudwatch ready: Service A 5xx alarm and SNS action"
echo "AWS setup done."
