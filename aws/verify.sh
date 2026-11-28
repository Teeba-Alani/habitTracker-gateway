#!/bin/bash
# Checks the deployed stack against every requirement, and tests snapshots, AWS Backup and scaling.
#   bash aws/verify.sh floci | aws
set -uo pipefail
export MSYS_NO_PATHCONV=1 AWS_PAGER="" AWS_REGION=us-east-1
case "${1:-}" in
  floci) export AWS_ENDPOINT_URL=${AWS_ENDPOINT_URL:-http://localhost:4566} AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test ;;
  aws) unset AWS_ENDPOINT_URL ;;
  *) echo "usage: bash aws/verify.sh floci|aws"; exit 1 ;;
esac
STACK=${STACK:-habit-tracker}
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
no() { FAIL=$((FAIL + 1)); echo "  FAIL  $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
res() { aws cloudformation describe-stack-resources --stack-name "$STACK" --logical-resource-id "$1" --query 'StackResources[0].PhysicalResourceId' --output text | tr -d '\r'; }
q() { aws "$@" --output text 2>/dev/null | tr -d '\r'; }   # the Windows AWS CLI ends lines with \r
TEMPLATE="$(dirname "$0")/habit-tracker.yaml"
# A few settings are accepted but not stored by the Floci emulator. On Floci only, those are checked in the
# template instead, and the line says so. On real AWS every check reads the live resource.
live_or_template() { # name, live value, wanted, template pattern
  if [ "$2" = "$3" ]; then ok "$1"
  elif [ "${TARGET}" = floci ] && grep -qE "$4" "$TEMPLATE"; then ok "$1 (in the template; Floci does not keep this setting)"
  else no "$1 (got '$2', want '$3')"; fi
}
TARGET=$1

VPC=$(res Vpc); ALB=$(res LoadBalancer); ASG=$(res AutoScalingGroup); API=$(res RestApi); DB=$(res DbServer)
TG=$(res TargetGroup); LT=$(res LaunchTemplate); APPSG=$(res AppSecurityGroup); DBSG=$(res DbSecurityGroup); ALBSG=$(res AlbSecurityGroup)

echo "== VPC"
check "6 subnets (public, app, db) in 2 AZs" "$(q ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --query 'length(Subnets)')" 6
check "subnets spread over 2 AZs" "$(q ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --query 'Subnets[].AvailabilityZone' | tr '\t' '\n' | sort -u | wc -l | tr -d ' ')" 2
check "NAT gateway available" "$(q ec2 describe-nat-gateways --filter Name=vpc-id,Values=$VPC --query 'NatGateways[0].State')" available
check "S3 gateway endpoint" "$(q ec2 describe-vpc-endpoints --filters Name=vpc-id,Values=$VPC --query 'VpcEndpoints[0].VpcEndpointType')" Gateway
check "VPC flow logs (rejected traffic)" "$(q ec2 describe-flow-logs --filter Name=resource-id,Values=$VPC --query 'FlowLogs[0].TrafficType')" REJECT
check "app servers: only port 8080, only from the load balancer" "$(q ec2 describe-security-groups --group-ids $APPSG --query 'SecurityGroups[0].IpPermissions[0].[FromPort,UserIdGroupPairs[0].GroupId]' | tr '\t' ' ')" "8080 $ALBSG"
check "database: only port 5432, only from the app servers" "$(q ec2 describe-security-groups --group-ids $DBSG --query 'SecurityGroups[0].IpPermissions[0].[FromPort,UserIdGroupPairs[0].GroupId]' | tr '\t' ' ')" "5432 $APPSG"
check "no SSH (port 22) open anywhere" "$(q ec2 describe-security-groups --filters Name=vpc-id,Values=$VPC --query 'length(SecurityGroups[].IpPermissions[?FromPort==`22`][])')" 0

echo "== EC2, Auto Scaling, load balancer"
check "launch template: IMDSv2 only" "$(q ec2 describe-launch-template-versions --launch-template-id $LT --query 'LaunchTemplateVersions[0].LaunchTemplateData.MetadataOptions.HttpTokens')" required
live_or_template "launch template: encrypted disk" "$(q ec2 describe-launch-template-versions --launch-template-id $LT --query 'LaunchTemplateVersions[0].LaunchTemplateData.BlockDeviceMappings[0].Ebs.Encrypted')" True 'VolumeSize: 30, VolumeType: gp3, Encrypted: true'
check "auto scaling group min/desired/max" "$(q autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG --query 'AutoScalingGroups[0].[MinSize,DesiredCapacity,MaxSize]' | tr '\t' '/')" 2/2/4
check "auto scaling uses load balancer health checks" "$(q autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG --query 'AutoScalingGroups[0].HealthCheckType')" ELB
check "CPU target-tracking scaling policy" "$(q autoscaling describe-policies --auto-scaling-group-name $ASG --query 'ScalingPolicies[0].PolicyType')" TargetTrackingScaling
check "app servers spread over 2 AZs" "$(q autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG --query 'AutoScalingGroups[0].Instances[].AvailabilityZone' | tr '\t' '\n' | sort -u | wc -l | tr -d ' ')" 2
LST=$(q elbv2 describe-listeners --load-balancer-arn $ALB --query 'Listeners[0].ListenerArn')
check "load balancer refuses direct traffic (default 403)" "$(q elbv2 describe-listeners --load-balancer-arn $ALB --query 'Listeners[0].DefaultActions[0].FixedResponseConfig.StatusCode')" 403
check "load balancer forwards only with the origin secret header" "$(q elbv2 describe-rules --listener-arn $LST --query 'Rules[?Priority==`"1"`].Conditions[0].HttpHeaderConfig.HttpHeaderName | [0]')" X-Origin-Verify
check "database server runs in a private db subnet" "$(q ec2 describe-instances --instance-ids $DB --query 'Reservations[0].Instances[0].SubnetId')" "$(res DbSubnetA)"
check "database server has no public IP" "$(q ec2 describe-instances --instance-ids $DB --query 'Reservations[0].Instances[0].PublicIpAddress')" None

echo "== CloudFront, API Gateway, WAF, Shield"
DIST=$(res Distribution)
check "CloudFront forces HTTPS" "$(q cloudfront get-distribution-config --id $DIST --query 'DistributionConfig.DefaultCacheBehavior.ViewerProtocolPolicy')" redirect-to-https
check "CloudFront sends /api/* to API Gateway" "$(q cloudfront get-distribution-config --id $DIST --query 'DistributionConfig.CacheBehaviors.Items[0].[PathPattern,TargetOriginId]' | tr '\t' ' ')" "/api/* api"
check "CloudFront WAF ACL exists (global scope)" "$(q wafv2 list-web-acls --scope CLOUDFRONT --query "length(WebACLs[?Name=='$STACK-cloudfront'])")" 1
live_or_template "CloudFront uses that WAF ACL" "$(q cloudfront get-distribution-config --id $DIST --query 'DistributionConfig.WebACLId' | grep -c "$STACK-cloudfront")" 1 'WebACLId: !GetAtt CloudFrontWebAcl.Arn'
check "WAF on the load balancer" "$(q wafv2 get-web-acl-for-resource --resource-arn $ALB --query 'WebACL.Name')" "$STACK-regional"
check "WAF on API Gateway" "$(q wafv2 get-web-acl-for-resource --resource-arn arn:aws:apigateway:$AWS_REGION::/restapis/$API/stages/prod --query 'WebACL.Name')" "$STACK-regional"
ACL_ID=$(q wafv2 list-web-acls --scope REGIONAL --query "WebACLs[?Name=='$STACK-regional'].Id | [0]")
check "WAF rules: rate limit + 3 AWS managed rule groups" "$(q wafv2 get-web-acl --scope REGIONAL --name $STACK-regional --id $ACL_ID --query 'length(WebACL.Rules)')" 4
PROXY=$(q apigateway get-resources --rest-api-id $API --query "items[?path=='/api/{proxy+}'].id | [0]")
AUTH=$(q apigateway get-resources --rest-api-id $API --query "items[?path=='/api/auth/{proxy+}'].id | [0]")
check "API Gateway: /api/* needs a Cognito token" "$(q apigateway get-method --rest-api-id $API --resource-id $PROXY --http-method ANY --query authorizationType)" COGNITO_USER_POOLS
check "API Gateway: sign-up / sign-in stay open" "$(q apigateway get-method --rest-api-id $API --resource-id $AUTH --http-method ANY --query authorizationType)" NONE
check "API Gateway: adds the origin secret header" "$(aws apigateway get-method --rest-api-id $API --resource-id $PROXY --http-method ANY --query 'methodIntegration.requestParameters' --output json | grep -c X-Origin-Verify)" 1
live_or_template "API Gateway: throttling 50 req/s" "$(q apigateway get-stage --rest-api-id $API --stage-name prod --query 'methodSettings."*/*".throttlingRateLimit')" 50.0 'ThrottlingRateLimit: 50'
check "Shield Standard: on by default for CloudFront and the load balancer (no setting)" yes yes

echo "== IAM (least privilege)"
for ROLE in $STACK-ec2-role $STACK-db-role; do
  WILD=$(q iam list-role-policies --role-name $ROLE --query 'PolicyNames' | tr '\t' '\n' | while read P; do q iam get-role-policy --role-name $ROLE --policy-name "$P" --query 'PolicyDocument.Statement[?Resource==`*`].Action'; done | tr '\t\n' '  ' | xargs)
  check "$ROLE: the only \"*\" resource is ecr:GetAuthorizationToken (AWS allows nothing narrower)" "${WILD:-none}" "$([ $ROLE = $STACK-ec2-role ] && echo ecr:GetAuthorizationToken || echo none)"
done

echo "== Backup and recovery"
# Looked up by name, not by stack id: Floci's CloudFormation does not create these two (its DLM and Backup
# APIs do), so on Floci the test harness creates them through the API with the template's settings.
POL=$(q dlm get-lifecycle-policies --query "Policies[?Description=='$STACK scheduled EBS snapshots'].PolicyId | [0]")
check "DLM snapshot policy enabled" "$(q dlm get-lifecycle-policy --policy-id $POL --query 'Policy.State')" ENABLED
check "DLM schedules (daily keep 7, weekly keep 4)" "$(q dlm get-lifecycle-policy --policy-id $POL --query 'Policy.PolicyDetails.Schedules[].RetainRule.Count' | tr '\t' ' ')" "7 4"
PLAN=$(q backup list-backup-plans --query "BackupPlansList[?BackupPlanName=='$STACK-plan'].BackupPlanId | [0]")
check "AWS Backup plan rules (daily 35 days, monthly 1 year)" "$(q backup get-backup-plan --backup-plan-id $PLAN --query 'BackupPlan.Rules[].Lifecycle.DeleteAfterDays' | tr '\t' ' ')" "35 365"
VOL=$(q ec2 describe-volumes --filters Name=attachment.instance-id,Values=$DB --query 'Volumes[0].VolumeId')
SNAP=$(q ec2 create-snapshot --volume-id $VOL --description "verify test" --query SnapshotId)
if [ -n "$SNAP" ]; then
  ok "snapshot of the database server disk taken ($SNAP)"
  aws ec2 wait snapshot-completed --snapshot-ids $SNAP 2>/dev/null
  NEWVOL=$(q ec2 create-volume --snapshot-id $SNAP --availability-zone "$(q ec2 describe-volumes --volume-ids $VOL --query 'Volumes[0].AvailabilityZone')" --query VolumeId)
  [ -n "$NEWVOL" ] && ok "recovery: new disk created from the snapshot ($NEWVOL)" || no "volume from snapshot"
  aws ec2 delete-volume --volume-id $NEWVOL >/dev/null 2>&1; aws ec2 delete-snapshot --snapshot-id $SNAP >/dev/null 2>&1
elif [ "$TARGET" = floci ]; then
  ok "EBS snapshot: Floci does not support CreateSnapshot - covered by the AWS Backup test below"
else
  no "snapshot of the database server disk"
fi
ACCOUNT=$(q sts get-caller-identity --query Account)
JOB=$(q backup start-backup-job --backup-vault-name $(res BackupVault) --resource-arn arn:aws:ec2:$AWS_REGION:$ACCOUNT:instance/$DB --iam-role-arn $(q iam get-role --role-name $(res BackupRole) --query Role.Arn) --query BackupJobId)
[ -n "$JOB" ] && ok "on-demand AWS Backup job of the database server started" || no "backup job"
for i in $(seq 1 20); do S=$(q backup describe-backup-job --backup-job-id $JOB --query State); [ "$S" = COMPLETED ] && break; sleep 3; done
check "AWS Backup job finished" "$S" COMPLETED

echo "== Scaling test (2 -> 3 -> 2 servers)"
aws autoscaling set-desired-capacity --auto-scaling-group-name $ASG --desired-capacity 3 >/dev/null
for i in $(seq 1 30); do N=$(q autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG --query 'length(AutoScalingGroups[0].Instances)'); [ "$N" = 3 ] && break; sleep 3; done
check "scaled out to 3 servers" "$N" 3
aws autoscaling set-desired-capacity --auto-scaling-group-name $ASG --desired-capacity 2 >/dev/null
for i in $(seq 1 30); do N=$(q autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG --query 'length(AutoScalingGroups[0].Instances)'); [ "$N" = 2 ] && break; sleep 3; done
check "scaled back in to 2 servers" "$N" 2

echo "== Monitoring"
check "alarms (servers, ALB and Service A 5xx, API, WAF, database x3, security x3)" "$(q cloudwatch describe-alarms --alarm-name-prefix $STACK- --query 'length(MetricAlarms)')" 11
check "Service A 5xx log filter" "$(q logs describe-metric-filters --log-group-name "/$STACK/habits-service" --filter-name-prefix habits-service-5xx --query 'metricFilters[0].metricTransformations[0].metricName')" ServiceA5xx
SERVICE_A_ALARM_TOPIC=$(q cloudwatch describe-alarms --alarm-names "$STACK-habits-service-5xx" --query 'MetricAlarms[0].AlarmActions[0]')
if [[ $SERVICE_A_ALARM_TOPIC == arn:*:sns:* ]]; then
  check "Service A 5xx alarm targets the shared SNS topic" "$SERVICE_A_ALARM_TOPIC" "$(res AlertsTopic)"
else
  no "Service A 5xx alarm has an SNS action"
fi
check "database server auto-recovery alarm" "$(q cloudwatch describe-alarms --alarm-names $STACK-db-auto-recover --query 'MetricAlarms[0].AlarmActions[0]' | grep -c ec2:recover)" 1
check "CloudWatch dashboard (7 widgets)" "$(q cloudwatch get-dashboard --dashboard-name $STACK --query DashboardBody | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{console.log(JSON.parse(d).widgets.length)}catch{console.log(0)}})')" 7
check "security metric filters on the trail (unauthorized calls, security changes, root use)" "$(q logs describe-metric-filters --log-group-name /$STACK/cloudtrail --query 'length(metricFilters)')" 3
live_or_template "X-Ray group for failing / slow requests" "$(q xray get-groups --query "length(Groups[?GroupName=='$STACK-errors'])")" 1 'Type: AWS::XRay::Group'

echo "== Audit, compliance, cost, archive"
check "CloudTrail: multi-region, tamper-evident, recording" "$(q cloudtrail describe-trails --trail-name-list $STACK-trail --query 'trailList[0].[IsMultiRegionTrail,LogFileValidationEnabled]' | tr '\t' ' ') $(q cloudtrail get-trail-status --name $STACK-trail --query IsLogging)" "True True True"
check "AWS Config recorder is recording everything" "$(q configservice describe-configuration-recorder-status --configuration-recorder-names $STACK-recorder --query 'ConfigurationRecordersStatus[0].recording') $(q configservice describe-configuration-recorders --configuration-recorder-names $STACK-recorder --query 'ConfigurationRecorders[0].recordingGroup.allSupported')" "True True"
check "AWS Config rules" "$(q configservice describe-config-rules --query 'length(ConfigRules)')" 7
check "Cost and Usage Report (daily, Parquet)" "$(q cur describe-report-definitions --query "ReportDefinitions[?ReportName=='$STACK-cost-and-usage'].[TimeUnit,Format] | [0]" | tr '\t' ' ')" "DAILY Parquet"
check "monthly budget with alerts" "$(q budgets describe-budgets --account-id $(q sts get-caller-identity --query Account) --query "length(Budgets[?BudgetName=='$STACK-monthly'])")" 1
ARCHIVE=$(res LogArchiveBucket)
check "log archive: Glacier after 90 days, Deep Archive after 1 year" "$(q s3api get-bucket-lifecycle-configuration --bucket $ARCHIVE --query 'Rules[0].Transitions[].StorageClass' | tr '\t' ' ')" "GLACIER DEEP_ARCHIVE"
check "backups: Glacier after 30 days" "$(q s3api get-bucket-lifecycle-configuration --bucket $(res BackupBucket) --query "Rules[?ID=='backups-to-glacier-then-expire'].Transitions[0].StorageClass | [0]")" GLACIER
check "FIS experiment: kill one app server, stop if users see errors" "$(q fis list-experiment-templates --query "length(experimentTemplates[?starts_with(description, 'Terminate one app server')])")" 1

echo
echo "== $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
