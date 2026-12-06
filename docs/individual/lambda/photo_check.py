"""ind-photo-check: проверка фото-вложения капсулы времени.

Запускается событием S3 (ObjectCreated в префиксе uploads/).
Скачивает байты картинки, спрашивает Rekognition про неприемлемое содержимое
и про то, что на фото, и кладёт итог в results/<имя>.json в тот же бакет.
Ключей доступа в коде нет: boto3 берёт временные ключи из роли Lambda.
"""
import json
import os
import urllib.parse
from datetime import datetime, timezone

import boto3
from botocore.exceptions import ClientError

s3 = boto3.client("s3")
rekognition = boto3.client("rekognition")

# Настройки приходят из переменных окружения функции, в коде порогов нет.
MIN_CONFIDENCE = float(os.environ.get("MIN_CONFIDENCE", "60"))
MAX_LABELS = int(os.environ.get("MAX_LABELS", "10"))
UPLOAD_PREFIX = os.environ.get("UPLOAD_PREFIX", "uploads/")
RESULT_PREFIX = os.environ.get("RESULT_PREFIX", "results/")


def check_photo(bucket, key):
    """Возвращает словарь с вердиктом ok/review и списками меток."""
    # 1. Скачиваем байты сами (нужно право s3:GetObject у роли функции).
    body = s3.get_object(Bucket=bucket, Key=key)["Body"].read()

    # 2. Два вызова Rekognition с одним и тем же порогом уверенности.
    moderation = rekognition.detect_moderation_labels(
        Image={"Bytes": body}, MinConfidence=MIN_CONFIDENCE
    )["ModerationLabels"]
    labels = rekognition.detect_labels(
        Image={"Bytes": body}, MaxLabels=MAX_LABELS, MinConfidence=MIN_CONFIDENCE
    )["Labels"]

    # 3. Любая метка модерации выше порога отправляет фото на ручную проверку.
    return {
        "verdict": "review" if moderation else "ok",
        "min_confidence": MIN_CONFIDENCE,
        "moderation_labels": [
            {"name": m["Name"], "parent": m.get("ParentName", ""), "confidence": round(m["Confidence"], 1)}
            for m in moderation
        ],
        "labels": [{"name": l["Name"], "confidence": round(l["Confidence"], 1)} for l in labels],
    }


def lambda_handler(event, context):
    done = []
    for record in event.get("Records", []):
        bucket = record["s3"]["bucket"]["name"]
        # В событии ключ приходит закодированным: пробел это "+", кириллица это %XX.
        key = urllib.parse.unquote_plus(record["s3"]["object"]["key"])
        if not key.startswith(UPLOAD_PREFIX):
            continue  # защита от петли: results/ сюда попасть не должен

        result = {"bucket": bucket, "key": key}
        try:
            result.update(check_photo(bucket, key))
        except ClientError as err:
            # Ошибку не бросаем наружу, чтобы S3 не повторял вызов: пишем её в JSON.
            result.update(
                verdict="error",
                error={"code": err.response["Error"]["Code"], "message": err.response["Error"]["Message"]},
            )
        result["checked_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")

        out_key = RESULT_PREFIX + key[len(UPLOAD_PREFIX):] + ".json"
        s3.put_object(
            Bucket=bucket,
            Key=out_key,
            Body=json.dumps(result, ensure_ascii=False, indent=2).encode("utf-8"),
            ContentType="application/json",
        )
        print(json.dumps({"key": key, "verdict": result["verdict"], "error": result.get("error", {}).get("code")}))
        done.append({"key": key, "verdict": result["verdict"], "result": out_key})
    return {"processed": done}
