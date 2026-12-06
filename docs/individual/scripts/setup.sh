#!/usr/bin/env bash
# Поднимает всё для практики "фильтр фото": бакет, роль, функцию и триггер.
# Те же команды, что в hands_on.md, части 1-3. Запускать из корня репозитория.
set -euo pipefail

# регион работы фиксируем явно, чтобы команды не ушли в другой регион
export AWS_REGION=eu-central-1
export AWS_DEFAULT_REGION=eu-central-1
BUCKET="${BUCKET:-ind-photos-maxsplavski}"
FUNC=ind-photo-check
ROLE=ind-photo-check-role
POLICY=ind-photo-check-policy
T=$(mktemp -d)   # свои временные файлы, чтобы не пересекаться с другими
TAGS_CLI="Key=Lab,Value=individual"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "регион $AWS_REGION, бакет $BUCKET"

# --- Часть 1. Бакет: закрытый, с тегами ---
aws s3api create-bucket --bucket "$BUCKET" --region "$AWS_REGION" \
  --create-bucket-configuration LocationConstraint="$AWS_REGION"
aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-tagging --bucket "$BUCKET" \
  --tagging "TagSet=[{Key=Lab,Value=individual},{Key=Name,Value=$BUCKET}]"

# --- Часть 2. Роль функции и политика с минимумом прав ---
cat > $T/trust.json <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
JSON

cat > $T/policy.json <<JSON
{"Version":"2012-10-17","Statement":[
 {"Sid":"ReadUploads","Effect":"Allow","Action":"s3:GetObject",
  "Resource":"arn:aws:s3:::$BUCKET/uploads/*"},
 {"Sid":"WriteResults","Effect":"Allow","Action":"s3:PutObject",
  "Resource":"arn:aws:s3:::$BUCKET/results/*"},
 {"Sid":"Rekognition","Effect":"Allow",
  "Action":["rekognition:DetectModerationLabels","rekognition:DetectLabels"],"Resource":"*"},
 {"Sid":"Logs","Effect":"Allow","Action":["logs:CreateLogStream","logs:PutLogEvents"],
  "Resource":"arn:aws:logs:$AWS_REGION:$ACCOUNT_ID:log-group:/aws/lambda/$FUNC:*"}]}
JSON

aws iam create-policy --policy-name "$POLICY" --policy-document file://$T/policy.json \
  --tags $TAGS_CLI Key=Name,Value=$POLICY >/dev/null
aws iam create-role --role-name "$ROLE" --assume-role-policy-document file://$T/trust.json \
  --tags $TAGS_CLI Key=Name,Value=$ROLE >/dev/null
aws iam attach-role-policy --role-name "$ROLE" --policy-arn "arn:aws:iam::$ACCOUNT_ID:policy/$POLICY"

# Группу логов создаём сами, чтобы у неё были тег и срок хранения.
aws logs create-log-group --log-group-name "/aws/lambda/$FUNC"
aws logs put-retention-policy --log-group-name "/aws/lambda/$FUNC" --retention-in-days 7
aws logs tag-resource --resource-arn "arn:aws:logs:$AWS_REGION:$ACCOUNT_ID:log-group:/aws/lambda/$FUNC" \
  --tags Lab=individual,Name="/aws/lambda/$FUNC"

# --- Часть 3. Функция и триггер ---
(cd lambda && zip -q -j $T/photo-check.zip photo_check.py)
echo "жду, пока роль станет видна Lambda (до 60 секунд)"
for i in $(seq 1 12); do
  sleep 5
  if aws lambda create-function --function-name "$FUNC" --runtime python3.13 \
      --handler photo_check.lambda_handler --timeout 30 --memory-size 256 \
      --role "arn:aws:iam::$ACCOUNT_ID:role/$ROLE" --zip-file fileb://$T/photo-check.zip \
      --environment "Variables={MIN_CONFIDENCE=60,MAX_LABELS=10}" \
      --tags Lab=individual,Name=$FUNC >/dev/null 2>$T/err.txt; then break; fi
  cat $T/err.txt
done
aws lambda wait function-active-v2 --function-name "$FUNC"

# S3 получает право вызывать функцию только для этого бакета и этого аккаунта.
aws lambda add-permission --function-name "$FUNC" --statement-id s3-invoke \
  --action lambda:InvokeFunction --principal s3.amazonaws.com \
  --source-arn "arn:aws:s3:::$BUCKET" --source-account "$ACCOUNT_ID" >/dev/null

FUNC_ARN=$(aws lambda get-function --function-name "$FUNC" --query Configuration.FunctionArn --output text)
aws s3api put-bucket-notification-configuration --bucket "$BUCKET" --notification-configuration "{
 \"LambdaFunctionConfigurations\":[{\"Id\":\"photo-uploaded\",\"LambdaFunctionArn\":\"$FUNC_ARN\",
 \"Events\":[\"s3:ObjectCreated:*\"],
 \"Filter\":{\"Key\":{\"FilterRules\":[{\"Name\":\"prefix\",\"Value\":\"uploads/\"}]}}}]}"
echo "готово"
