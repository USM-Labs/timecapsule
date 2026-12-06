# Hands-on. Фильтр фото вложения: S3, Lambda и Amazon Rekognition

Приложение TimeCapsule принимает к капсуле фотографии-вложения. Прежде чем показать фото адресату через десять лет, хочется убедиться, что в нём нет ничего неприемлемого, и заодно получить список того, что на снимке изображено. В этой практике вы построите такой фильтр целиком на сервисах AWS: фото попадает в бакет S3, S3 запускает функцию Lambda, функция скачивает байты снимка, отдаёт их Amazon Rekognition и записывает итог (`ok` или `review` и список меток) файлом JSON в тот же бакет. Ключей доступа в коде не будет: функция работает под ролью.

Практика построена на руководстве AWS "Tutorial: Using an Amazon S3 trigger to invoke a Lambda function"[^1]: оттуда взята связка "бакет, роль, функция, триггер". Сценарий (проверка снимка, две операции Rekognition, вердикт, результат в `results/`) и данные мои.

## Что получится в конце

- Закрытый бакет `ind-photos-<ник>` в регионе Frankfurt с двумя префиксами: `uploads/` (входящие снимки) и `results/` (итоги проверки).
- Роль `ind-photo-check-role` и политика `ind-photo-check-policy`, в которых перечислены только пять нужных действий.
- Функция `ind-photo-check` (Python 3.13), запускаемая событием S3.
- Четыре проверенных снимка: щенок и игрушечный поезд получают `ok`, кружка пива получает `review`, коктейли получают `ok` или `review` в зависимости от порога.
- Три сломанных запроса и объяснение каждой ошибки: текстовый файл под видом `.jpg`, функция без права читать бакет, снимок тяжелее 5 МБ.
- Понимание того, как порог `MinConfidence` меняет и список меток, и вердикт.

## Перед началом

- Вы работаете в регионе `Europe (Frankfurt) eu-central-1`. Проверьте регион в правом верхнем углу консоли.
- Вам нужна консоль AWS и `AWS CloudShell` (значок `>_` в верхней панели). Все команды ниже выполняются в CloudShell: учётные данные он берёт у вашего пользователя консоли, поэтому ключи нигде не вводятся.
- Бюджет `ZeroSpend` из ЛР2 должен быть включён.
- Имя бакета: `ind-photos-<ник>`, где `<ник>` это ваш логин латиницей строчными буквами. В тексте и на рисунках используется `maxsplavski`. Имя бакета глобально уникально, поэтому подставьте своё.
- Все ресурсы получают префикс `ind-` и тег `Lab` со значением `individual`. Это требование индивидуальной работы, и по нему вы в конце найдёте и удалите всё созданное.
- Закладывайте около 40 минут. Практика стоит доли цента: Rekognition берёт $0.001 за снимок на операцию, а у аккаунта есть бесплатный уровень и кредиты. Подробный расчёт в `README.md`.

> [!NOTE]
> Вместо шагов 1-6 можно запустить `scripts/setup.sh` из репозитория: он выполняет ровно те же команды. Но если вы повторяете практику впервые, пройдите шаги руками. Тогда в голове останется картина "кто кого вызывает".

## Часть 1. Подготовка в CloudShell

### Шаг 1. Откройте CloudShell и получите файлы практики

Откройте CloudShell (значок `>_` в верхней панели консоли). Первый запуск занимает около минуты. Затем получите репозиторий с кодом функции и тестовыми снимками:

```bash
git clone https://github.com/USM-Labs/timecapsule.git
cd timecapsule/docs/individual
ls samples lambda
```

Вы должны увидеть шесть файлов в `samples/` (четыре фото, файл `notes-as-photo.jpg` и `puppy-big.jpg`) и файл `photo_check.py` в `lambda/`.

> [!NOTE]
> Происхождение снимков и их лицензии описаны в разделе "Источники картинок" в конце файла. Все они CC0 или сделаны мной. Людей на снимках нет, и это сознательное решение: снимки идут в облачный сервис анализа, и чужим лицам там не место.

### Шаг 2. Задайте переменные

Следующие команды используют одни и те же имена, поэтому запишите их в переменные. Поменяйте `maxsplavski` на свой ник:

```bash
# все команды идут во Франкфурт
export AWS_REGION=eu-central-1
export AWS_DEFAULT_REGION=eu-central-1
export BUCKET=ind-photos-maxsplavski
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "$BUCKET в $AWS_REGION"
```

Номер аккаунта нужен для адресов в политике. Не копируйте его в отчёт и на рисунки.

> [!WARNING]
> Пишите `${ACCOUNT_ID}` в фигурных скобках, когда за именем переменной идёт двоеточие. Я сам потерял полчаса на этом: в zsh запись `$ACCOUNT_ID:log-group` превращается в `$ACCOUNT_ID` с модификатором `:l` и теряет часть адреса, политика получается испорченной, а сообщений об ошибке нет. В CloudShell (bash) этого не случится, но привычка с фигурными скобками бесплатна.

## Часть 2. Бакет

### Шаг 3. Создайте бакет

```bash
aws s3api create-bucket --bucket "$BUCKET" --region "$AWS_REGION" \
  --create-bucket-configuration LocationConstraint="$AWS_REGION"
aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-tagging --bucket "$BUCKET" \
  --tagging "TagSet=[{Key=Lab,Value=individual},{Key=Name,Value=$BUCKET}]"
```

Три команды делают три вещи: создают бакет во Франкфурте, включают Block Public Access (бакет закрыт для всех, кроме вашего аккаунта) и вешают теги. Бакет, созданный через `s3api`, получает остальные настройки по умолчанию: ACL отключены, шифрование SSE-S3 включено, как в Hands-on 6.1.

### Шаг 4. Проверьте бакет в консоли

Откройте `S3` и найдите бакет `ind-photos-<ник>` (_1_). На вкладке `Properties` в блоке `Tags` должны быть два тега: `Lab = individual` (_2_) и `Name` (_3_). На вкладке `Permissions` в `Block public access` написано `On`.

![console-bucket-tags](img/console-bucket-tags.png)

_Рисунок 2.1. Бакет `ind-photos-<ник>`: теги `Lab` и `Name` на вкладке `Properties`_

## Часть 3. Роль, которая позволяет функции ровно то, что ей нужно

Функция не должна иметь права на всё. Ей нужно:

| Действие | Где | Зачем |
| --- | --- | --- |
| `s3:GetObject` | `uploads/*` | скачать снимок |
| `s3:PutObject` | `results/*` | записать итог |
| `rekognition:DetectModerationLabels` | без ограничения по ресурсу | спросить про неприемлемое содержимое |
| `rekognition:DetectLabels` | без ограничения по ресурсу | спросить, что на снимке |
| `logs:CreateLogStream`, `logs:PutLogEvents` | группа логов функции | писать в CloudWatch Logs |

Для операций Rekognition поле `Resource` равно `*`: эти две операции не работают с ресурсами, которыми вы управляете (в отличие от коллекций лиц).

### Шаг 5. Создайте политику

```bash
cat > policy.json <<JSON
{"Version":"2012-10-17","Statement":[
 {"Sid":"ReadUploads","Effect":"Allow","Action":"s3:GetObject",
  "Resource":"arn:aws:s3:::${BUCKET}/uploads/*"},
 {"Sid":"WriteResults","Effect":"Allow","Action":"s3:PutObject",
  "Resource":"arn:aws:s3:::${BUCKET}/results/*"},
 {"Sid":"Rekognition","Effect":"Allow",
  "Action":["rekognition:DetectModerationLabels","rekognition:DetectLabels"],"Resource":"*"},
 {"Sid":"Logs","Effect":"Allow","Action":["logs:CreateLogStream","logs:PutLogEvents"],
  "Resource":"arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:/aws/lambda/ind-photo-check:*"}]}
JSON
aws iam create-policy --policy-name ind-photo-check-policy --policy-document file://policy.json \
  --tags Key=Lab,Value=individual Key=Name,Value=ind-photo-check-policy
```

В выводе будет блок `Policy` с `Arn`, в котором есть номер вашего аккаунта. Для отчёта его закрывайте.

### Шаг 6. Создайте роль и подключите политику

Роль доверяет сервису Lambda: он может её "надеть" на время выполнения функции.

```bash
cat > trust.json <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
JSON
aws iam create-role --role-name ind-photo-check-role --assume-role-policy-document file://trust.json \
  --tags Key=Lab,Value=individual Key=Name,Value=ind-photo-check-role
aws iam attach-role-policy --role-name ind-photo-check-role \
  --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/ind-photo-check-policy"
```

### Шаг 7. Посмотрите роль в консоли

Откройте `IAM` > `Roles` и найдите `ind-photo-check-role` (_1_). На вкладке `Permissions` одна политика `ind-photo-check-policy` (_2_). Раскройте её и откройте `JSON`: должны быть четыре блока с идентификаторами `ReadUploads`, `WriteResults`, `Rekognition`, `Logs` (_3_). На вкладке `Trust relationships` доверенный сервис `lambda.amazonaws.com`.

![console-role-policy](img/console-role-policy.png)

_Рисунок 3.1. Роль `ind-photo-check-role` и JSON политики `ind-photo-check-policy`_

## Часть 4. Функция и триггер

### Шаг 8. Просмотрите код функции

Откройте `lambda/photo_check.py` (`cat lambda/photo_check.py`). Весь смысл функции в одном методе `check_photo`:

1. `s3.get_object(...)` скачивает байты снимка. Для этого нужно право `s3:GetObject`.
2. `detect_moderation_labels` и `detect_labels` получают эти байты и один и тот же порог `MinConfidence`.
3. Если среди меток модерации есть хоть одна, итог `review`, иначе `ok`.
4. Итог записывается в `results/<имя>.json`, а ошибка Rekognition или S3 не пробрасывается наружу, а записывается в тот же JSON с вердиктом `error`.

Порог и число меток берутся из переменных окружения `MIN_CONFIDENCE` и `MAX_LABELS`, в коде их нет.

### Шаг 9. Создайте группу логов

Группу логов Lambda создала бы сама при первом запуске, но тогда у неё не будет тега и срока хранения. Создайте её заранее:

```bash
aws logs create-log-group --log-group-name /aws/lambda/ind-photo-check
aws logs put-retention-policy --log-group-name /aws/lambda/ind-photo-check --retention-in-days 7
aws logs tag-resource \
  --resource-arn "arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:/aws/lambda/ind-photo-check" \
  --tags Lab=individual,Name=/aws/lambda/ind-photo-check
```

### Шаг 10. Создайте функцию

```bash
zip -j photo-check.zip lambda/photo_check.py
sleep 10   # роль должна успеть "дойти" до Lambda
aws lambda create-function --function-name ind-photo-check --runtime python3.13 \
  --handler photo_check.lambda_handler --timeout 30 --memory-size 256 \
  --role "arn:aws:iam::${ACCOUNT_ID}:role/ind-photo-check-role" \
  --zip-file fileb://photo-check.zip \
  --environment "Variables={MIN_CONFIDENCE=60,MAX_LABELS=10}" \
  --tags Lab=individual,Name=ind-photo-check
aws lambda wait function-active-v2 --function-name ind-photo-check
```

Если вместо создания команда отвечает `The role defined for the function cannot be assumed by Lambda`, роль ещё не распространилась: подождите 10 секунд и повторите.

### Шаг 11. Разрешите S3 вызывать функцию и создайте триггер

Это два отдельных действия. Первое разрешает сервису S3 вызывать функцию (политика на стороне функции), второе говорит бакету, о каких событиях сообщать (настройка на стороне бакета).

```bash
aws lambda add-permission --function-name ind-photo-check --statement-id s3-invoke \
  --action lambda:InvokeFunction --principal s3.amazonaws.com \
  --source-arn "arn:aws:s3:::${BUCKET}" --source-account "${ACCOUNT_ID}"

FUNC_ARN=$(aws lambda get-function --function-name ind-photo-check \
  --query Configuration.FunctionArn --output text)
aws s3api put-bucket-notification-configuration --bucket "$BUCKET" --notification-configuration "{
 \"LambdaFunctionConfigurations\":[{\"Id\":\"photo-uploaded\",\"LambdaFunctionArn\":\"$FUNC_ARN\",
 \"Events\":[\"s3:ObjectCreated:*\"],
 \"Filter\":{\"Key\":{\"FilterRules\":[{\"Name\":\"prefix\",\"Value\":\"uploads/\"}]}}}]}"
```

`--source-account` защищает от подмены: функцию сможет вызывать только бакет с этим именем из вашего аккаунта. Фильтр `prefix = uploads/` нужен для того, чтобы запись результата в `results/` не запускала функцию снова: иначе получится бесконечная петля.

### Шаг 12. Посмотрите функцию в консоли

Откройте `Lambda` > `Functions` > `ind-photo-check`. На схеме вверху слева должен быть блок `S3` (_1_), подключённый к функции. Вкладка `Configuration` > `Environment variables` показывает `MIN_CONFIDENCE = 60` и `MAX_LABELS = 10` (_2_). В `Configuration` > `Permissions` указана роль `ind-photo-check-role` (_3_).

![console-lambda-trigger](img/console-lambda-trigger.png)

_Рисунок 4.1. Функция `ind-photo-check`: триггер S3 на схеме и роль в настройках_

![console-lambda-env](img/console-lambda-env.png)

_Рисунок 4.2. Переменные окружения функции: порог и максимум меток_

## Часть 5. Первая проверка: главная возможность

### Шаг 13. Загрузите первый снимок

```bash
aws s3 cp samples/puppy.jpg s3://$BUCKET/uploads/puppy.jpg --no-progress
sleep 5
aws s3 ls s3://$BUCKET/results/
aws s3 cp s3://$BUCKET/results/puppy.jpg.json -
```

Вы клали только фото, а в `results/` появился файл `puppy.jpg.json`. Это сделала функция: загрузка в `uploads/` создала событие, S3 вызвал функцию, функция записала итог. В JSON есть `"verdict": "ok"` и список меток с уверенностью: `Dog`, `Puppy`, `Pet` около 99.8 и `Poodle` около 78.

![Рисунок 5.1. Загрузка снимка и готовый результат](img/t01-upload-result.png)

_Рисунок 5.1. Загрузка снимка и результат функции для `puppy.jpg`_

> [!NOTE]
> Если файл не появился через 10 секунд, смотрите журнал: `aws logs tail /aws/lambda/ind-photo-check --since 5m`. Чаще всего это нехватка прав (см. часть 6, шаг 18) или забытый `add-permission`.

### Шаг 14. Загрузите остальные снимки

```bash
aws s3 cp samples/ s3://$BUCKET/uploads/ --recursive --exclude "*" \
  --include "toy-train.jpg" --include "beer-mug.jpg" --include "cocktails.jpg" --no-progress
sleep 8
for k in puppy toy-train beer-mug cocktails; do
  aws s3 cp s3://$BUCKET/results/$k.jpg.json - | jq -c '{key,verdict,moderation:[.moderation_labels[]|"\(.name) \(.confidence)"],labels:[.labels[]|"\(.name) \(.confidence)"]}'
done
```

Ожидаемый результат: `puppy` и `toy-train` получают `ok`, `beer-mug` получает `review` с метками модерации `Alcohol` и `Alcoholic Beverages` около 99.9, `cocktails` получает `ok`. Последнее мы разберём в шаге 20: на снимке с коктейлями алкоголь в метках модерации определён хуже, чем на снимке с пивом, и порог 60 его отсекает.

![Рисунок 5.2. Вердикты по четырём снимкам](img/t02-four-photos.png)

_Рисунок 5.2. Вердикты и метки по четырём снимкам_

> [!NOTE]
> У снимка с игрушечным поездом среди меток есть `Tank`, `Military` и `Weapon` (около 76). Но вердикт `ok`: эти слова пришли из `DetectLabels`, который описывает содержимое, а решение принимает `DetectModerationLabels`. Две операции отвечают на разные вопросы, поэтому в функции они вызываются обе.

### Шаг 15. Посмотрите результаты и журнал в консоли

В `S3` откройте бакет и префикс `results/` (_1_): в списке файлы `*.jpg.json` по числу снимков. Откройте любой, кнопка `Open` или `Download`, и найдите поля `verdict` и `labels`.

В `CloudWatch` > `Log groups` > `/aws/lambda/ind-photo-check` откройте последний `Log stream` (_2_). Там для каждого запуска строки `START`, `END`, `REPORT` и наша строка вида `{"key": "uploads/puppy.jpg", "verdict": "ok", "error": null}` (_3_). Поле `Duration` в `REPORT` около 600-800 мс.

![console-results-listing](img/console-results-listing.png)

_Рисунок 5.3. Префикс `results/` в бакете: по одному JSON на снимок_

![console-cloudwatch-log](img/console-cloudwatch-log.png)

_Рисунок 5.4. Журнал функции: строка с вердиктом на каждый снимок_

### Шаг 16. Вызовите функцию напрямую

Иногда не хочется загружать файл, чтобы проверить функцию. Тогда можно подать ей событие самому. Лежащий в репозитории `samples/event-toy-train.json` это урезанное событие S3 с именем бакета и ключом (для вашего бакета поменяйте имя внутри файла):

```bash
sed -i "s/ind-photos-maxsplavski/$BUCKET/" samples/event-toy-train.json
aws lambda invoke --function-name ind-photo-check --cli-binary-format raw-in-base64-out \
  --payload fileb://samples/event-toy-train.json out.json --query "{status:StatusCode,error:FunctionError}"
cat out.json
```

`StatusCode 200` и пустой `FunctionError` значат, что функция отработала без исключений, а в `out.json` лежит то, что она вернула: ключ, вердикт и путь к файлу результата. Результат при этом записывается в `results/` тем же способом.

![Рисунок 5.5. Прямой вызов функции](img/t03-invoke.png)

_Рисунок 5.5. Прямой вызов `aws lambda invoke` и ответ функции_

## Часть 6. Что будет, если

Четыре проверки. Каждая ломает один элемент цепочки и показывает, какое именно сообщение об ошибке приходит и от какого сервиса.

### Шаг 17. Не картинка под видом картинки

```bash
cat samples/notes-as-photo.jpg
aws s3 cp samples/notes-as-photo.jpg s3://$BUCKET/uploads/notes-as-photo.jpg --no-progress
sleep 5
aws s3 cp s3://$BUCKET/results/notes-as-photo.jpg.json -
```

В `samples/notes-as-photo.jpg` лежит две строки текста. S3 принял файл: бакету безразлично, что внутри. Функция скачала его и отдала Rekognition, а тот ответил `InvalidImageFormatException`: "Request has invalid image format". Rekognition смотрит на содержимое, а не на расширение, и принимает только JPEG и PNG. Функция записала ошибку в JSON с вердиктом `error`, а не `ok`: непроверенный снимок не должен выглядеть проверенным.

![Рисунок 6.1. Текстовый файл с расширением .jpg](img/t04-whatif-a-text.png)

_Рисунок 6.1. Текстовый файл под видом `.jpg`: `InvalidImageFormatException`_

### Шаг 18. Отозвать у роли право читать бакет

Создайте новую версию политики без `s3:GetObject`. Бакет, снимок и код остаются прежними, меняется только то, что разрешает роль.

```bash
cat > noget.json <<JSON
{"Version":"2012-10-17","Statement":[
 {"Sid":"WriteResults","Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::${BUCKET}/results/*"},
 {"Sid":"Rekognition","Effect":"Allow","Action":["rekognition:DetectModerationLabels","rekognition:DetectLabels"],"Resource":"*"},
 {"Sid":"Logs","Effect":"Allow","Action":["logs:CreateLogStream","logs:PutLogEvents"],"Resource":"arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:/aws/lambda/ind-photo-check:*"}]}
JSON
NEW=$(aws iam create-policy-version --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/ind-photo-check-policy" \
  --policy-document file://noget.json --set-as-default --query PolicyVersion.VersionId --output text)
echo "новая версия: $NEW"
sleep 12
aws s3api delete-object --bucket $BUCKET --key results/puppy.jpg.json
aws s3 cp samples/puppy.jpg s3://$BUCKET/uploads/puppy.jpg --no-progress
sleep 6
aws s3 cp s3://$BUCKET/results/puppy.jpg.json - | jq .error
aws logs tail /aws/lambda/ind-photo-check --since 3m --format short --filter-pattern verdict
```

Теперь в JSON ошибка `AccessDenied` с текстом: пользователь `assumed-role/ind-photo-check-role/ind-photo-check` не имеет права `s3:GetObject` на `uploads/puppy.jpg`, потому что ни одна политика идентичности его не разрешает. Это ответ S3, а не Rekognition: функция скачивает байты сама, и отказ приходит на скачивании, ещё до обращения к Rekognition. В журнале та же ошибка видна в строке `"error": "AccessDenied"`. Обратите внимание: `PutObject` в `results/` по-прежнему разрешён, поэтому даже сообщение об ошибке доехало до бакета.

После проверки верните права:

```bash
aws iam set-default-policy-version --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/ind-photo-check-policy" --version-id v1
aws iam delete-policy-version --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/ind-photo-check-policy" --version-id "$NEW"
```

(Переменная `NEW` хранит идентификатор версии без `s3:GetObject`; если вы потеряли её, `aws iam list-policy-versions` покажет все версии.)

![Рисунок 6.2. Роль без s3:GetObject](img/t05-whatif-b-noget.png)

_Рисунок 6.2. Политика без `s3:GetObject`: `AccessDenied` в результате и в журнале, затем возврат прав_

![console-cloudwatch-accessdenied](img/console-cloudwatch-accessdenied.png)

_Рисунок 6.3. Строка с `AccessDenied` в журнале функции (ARN роли закрыт)_

> [!WARNING]
> Если в журнале после правки политики пусто, проверьте, не потеряли ли вы в новой версии блок `Logs` или не испортился ли в нём адрес группы логов. Без права писать в логи функция продолжает работать, но вы остаётесь без диагностики.

### Шаг 19. Снимок тяжелее 5 МБ

```bash
ls -l samples/puppy-big.jpg
aws s3 cp samples/puppy-big.jpg s3://$BUCKET/uploads/puppy-big.jpg --no-progress
sleep 6
aws s3 cp s3://$BUCKET/results/puppy-big.jpg.json -
aws rekognition detect-labels --image "{\"S3Object\":{\"Bucket\":\"$BUCKET\",\"Name\":\"uploads/puppy-big.jpg\"}}" \
  --max-labels 3 --query "Labels[].[Name,Confidence]" --output text
```

`puppy-big.jpg` это тот же щенок, увеличенный до 4000x2667, примерно 6.8 МиБ. S3 такой файл принимает без возражений, функция его скачивает, но Rekognition отвечает `ValidationException`: поле `image.bytes` длиннее 5 242 880 байт. Лимит 5 МБ действует именно для байтов, переданных в запросе. Последняя команда показывает обходной путь: если отдать Rekognition не байты, а ссылку на объект в S3 (`S3Object`), лимит 15 МБ, и тот же снимок обрабатывается (`Canine`, `Dog`, `Puppy`). Эта проверка выполнена из CLI под вашим пользователем, а не под ролью функции. Чтобы функция работала так же, ей нужно передавать `S3Object` вместо `Bytes`. Права роли при этом не отменяются: Rekognition читает объект с правами вызывающего, поэтому `s3:GetObject` по-прежнему нужен.

![Рисунок 6.4. Снимок тяжелее 5 МБ](img/t07-whatif-d-big.png)

_Рисунок 6.4. 6.8 МиБ как байты не проходят, как ссылка на объект S3 проходят_

### Шаг 20. Порог уверенности

Один и тот же снимок можно проверять с разной строгостью. Порог задаёт переменная `MIN_CONFIDENCE`. Сравните 90 и 50 на двух снимках:

```bash
for T in 90 50; do
  aws lambda update-function-configuration --function-name ind-photo-check \
    --environment "Variables={MIN_CONFIDENCE=$T,MAX_LABELS=10}" >/dev/null
  aws lambda wait function-updated --function-name ind-photo-check
  for k in cocktails toy-train; do
    sed "s#toy-train#$k#" samples/event-toy-train.json > /tmp/ev.json
    aws lambda invoke --function-name ind-photo-check --cli-binary-format raw-in-base64-out \
      --payload fileb:///tmp/ev.json /dev/null >/dev/null
    aws s3 cp s3://$BUCKET/results/$k.jpg.json - | jq -c '{key,min_confidence,verdict,moderation:[.moderation_labels[]|"\(.name) \(.confidence)"],labels:[.labels[]|"\(.name) \(.confidence)"]}'
  done
done
```

Результат: при пороге 90 коктейли получают `ok` и пять-шесть меток (`Glass`, `Pub`, `Goblet`, `Dining Table`...), а при пороге 50 `review` с метками модерации `Alcohol` и `Alcoholic Beverages` около 57 и десятью метками, среди них `Alcohol 88`, `Cocktail 86`. У поезда при пороге 90 остаются только `Machine` и `Wheel` (95), при 50 набираются `Robot`, `Motor`, `Engine`, `Railway` (около 55).

Это не ошибка сервиса, а параметр. Порог выше пропускает сомнительное, порог ниже отправляет на ручную проверку больше снимков. Подбирать его нужно под цену ошибки: пропуск неприемлемого фото и лишняя ручная проверка стоят по-разному.

Верните порог 60:

```bash
aws lambda update-function-configuration --function-name ind-photo-check \
  --environment "Variables={MIN_CONFIDENCE=60,MAX_LABELS=10}" >/dev/null
```

![Рисунок 6.5. Порог 90 и порог 50](img/t06-whatif-c-threshold.png)

_Рисунок 6.5. Один снимок при `MinConfidence` 90 и 50: меняются и метки, и вердикт_

> [!NOTE]
> Уверенность Rekognition слегка меняется от запроса к запросу в пределах нескольких процентов: у снимка с коктейлями метка `Alcohol` в моих проверках показала 53 и 57. Поэтому в сомнительной зоне не ждите воспроизведения цифр до десятых.

## Часть 7. Проверка результата

Отметьте, что у вас получилось:

- [ ] В бакете два префикса, а у каждого загруженного снимка есть парный `.json` в `results/`.
- [ ] Для `beer-mug.jpg` вердикт `review`, для `puppy.jpg` и `toy-train.jpg` вердикт `ok`.
- [ ] Для `notes-as-photo.jpg` в результате `InvalidImageFormatException`, для `puppy-big.jpg` `ValidationException`.
- [ ] Вы воспроизвели `AccessDenied` после отзыва `s3:GetObject` и вернули права.
- [ ] Ни в коде, ни в командах нет ключей доступа. Проверка: `grep -rn "AKIA\|aws_secret" lambda scripts` ничего не находит.
- [ ] Ресурсы видны по тегу: в `Resource Groups & Tag Editor` при выборе региона `eu-central-1`, типа "All supported resource types" и тега `Lab = individual` находятся бакет, функция и группа логов. Роль IAM этим способом не находится, её удаляют отдельно.

![Рисунок 7.2. Проверка тегов и роли из командной строки](img/t08-tags.png)

_Рисунок 7.2. Теги ресурсов и политика роли в командной строке_

## Часть 8. Удаление ресурсов

Практику можно поднять заново примерно за десять минут по этому файлу, поэтому удаляйте всё сразу после проверки. Ресурсы с тегом `Lab = individual` удаляются по заданию через Tag Editor, но Tag Editor видит не всё, поэтому ниже порядок явных шагов. Тот же порядок выполняет `scripts/teardown.sh`.

1. Триггер и функция.

   ```bash
   aws s3api put-bucket-notification-configuration --bucket "$BUCKET" --notification-configuration '{}'
   aws lambda delete-function --function-name ind-photo-check
   ```

2. Бакет: сначала объекты, потом сам бакет.

   ```bash
   aws s3 rm "s3://$BUCKET" --recursive
   aws s3api delete-bucket --bucket "$BUCKET"
   ```

3. Группа логов. Tag Editor её покажет, но удаляется она отдельно: `Lambda` не удаляет логи вместе с функцией.

   ```bash
   aws logs delete-log-group --log-group-name /aws/lambda/ind-photo-check
   ```

4. IAM: сначала отсоединить политику от роли, потом удалить старые версии политики (если вы возвращали права, их могло остаться несколько), потом политику и роль.

   ```bash
   POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/ind-photo-check-policy"
   aws iam detach-role-policy --role-name ind-photo-check-role --policy-arn "$POLICY_ARN"
   for v in $(aws iam list-policy-versions --policy-arn "$POLICY_ARN" \
       --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text); do
     aws iam delete-policy-version --policy-arn "$POLICY_ARN" --version-id "$v"
   done
   aws iam delete-policy --policy-arn "$POLICY_ARN"
   aws iam delete-role --role-name ind-photo-check-role
   ```

5. Убедитесь, что ничего не осталось: список в Tag Editor пуст, `aws iam get-role --role-name ind-photo-check-role` отвечает `NoSuchEntity`, в консоли Lambda нет функции, S3 не показывает бакет.
6. Через сутки откройте `Billing and Cost Management` и убедитесь, что новых строк по Rekognition, Lambda и S3 нет: часть расходов попадает в счёт с задержкой.

## Вопросы для самопроверки

1. Какое право роли функции позволяет ей скачать снимок и в каком месте цепочки вы увидели отказ, когда его не стало?
2. Почему триггер ограничен префиксом `uploads/`? Что произойдёт, если его снять?
3. Чем отличаются метки `DetectLabels` от меток `DetectModerationLabels` и почему вердикт строится только по вторым?
4. Как передать Rekognition снимок размером 10 МБ и почему с байтами это не работает?
5. Как порог `MinConfidence` влияет на количество снимков, которые попадут на ручную проверку?

## Источники картинок

| Файл | Источник | Лицензия |
| --- | --- | --- |
| `samples/puppy.jpg` | StockSnap, "Black Puppy" (WR0AOMZ11V): https://stocksnap.io/photo/black-puppy-WR0AOMZ11V | CC0 |
| `samples/toy-train.jpg` | StockSnap, "Toy Train" (WNGCRQGLJR): https://stocksnap.io/photo/toy-train-WNGCRQGLJR | CC0 |
| `samples/beer-mug.jpg` | StockSnap, "Beer Pint" (WPER6NCX1U): https://stocksnap.io/photo/beer-pint-WPER6NCX1U | CC0 |
| `samples/cocktails.jpg` | StockSnap, "Bar Cocktail" (BCCC5FC95F): https://stocksnap.io/photo/bar-cocktail-BCCC5FC95F | CC0 |
| `samples/puppy-big.jpg` | производная от `puppy.jpg`: увеличена до 4000x2667 с добавлением шума, чтобы файл превысил 5 МБ | CC0, как оригинал |
| `samples/notes-as-photo.jpg` | текстовый файл, сделан мной | мой |

Лицензия каждого снимка CC0 указана в каталоге Openverse, который индексирует StockSnap; ссылки на страницы источников выше. На снимках нет людей.

[^1]: Amazon Web Services (2026). _Tutorial: Using an Amazon S3 trigger to invoke a Lambda function_. AWS Lambda Developer Guide. Available at: https://docs.aws.amazon.com/lambda/latest/dg/with-s3-example.html
