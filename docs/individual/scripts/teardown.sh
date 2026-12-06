#!/usr/bin/env bash
# Удаляет всё, что создал setup.sh, включая то, что не видит Tag Editor:
# роль, политику, группу логов. Бакет без версионирования, поэтому достаточно удалить объекты.
set -uo pipefail

# регион работы фиксируем явно, чтобы команды не ушли в другой регион
export AWS_REGION=eu-central-1
export AWS_DEFAULT_REGION=eu-central-1
BUCKET="${BUCKET:-ind-photos-maxsplavski}"
FUNC=ind-photo-check
ROLE=ind-photo-check-role
POLICY=ind-photo-check-policy
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

# 1. Триггер и функция
aws s3api put-bucket-notification-configuration --bucket "$BUCKET" --notification-configuration '{}'
aws lambda delete-function --function-name "$FUNC"

# 2. Бакет: сначала объекты, потом сам бакет
aws s3 rm "s3://$BUCKET" --recursive
aws s3api delete-bucket --bucket "$BUCKET"

# 3. Группа логов (создаётся функцией, тегами Tag Editor её не найдёт)
aws logs delete-log-group --log-group-name "/aws/lambda/$FUNC"

# 4. IAM: отсоединить политику, удалить старые версии, затем политику и роль
POLICY_ARN="arn:aws:iam::$ACCOUNT_ID:policy/$POLICY"
aws iam detach-role-policy --role-name "$ROLE" --policy-arn "$POLICY_ARN"
for v in $(aws iam list-policy-versions --policy-arn "$POLICY_ARN" \
    --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text); do
  aws iam delete-policy-version --policy-arn "$POLICY_ARN" --version-id "$v"
done
aws iam delete-policy --policy-arn "$POLICY_ARN"
aws iam delete-role --role-name "$ROLE"

echo "проверка остатков:"
aws s3api head-bucket --bucket "$BUCKET" 2>&1 | head -1
aws lambda get-function --function-name "$FUNC" 2>&1 | head -1
aws iam get-role --role-name "$ROLE" 2>&1 | head -1
aws logs describe-log-groups --log-group-name-prefix "/aws/lambda/$FUNC" --query 'logGroups[].logGroupName'
