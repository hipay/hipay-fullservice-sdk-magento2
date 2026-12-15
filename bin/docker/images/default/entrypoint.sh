#!/bin/bash
set -e

echo "whoami: $(whoami)"

COLOR_SUCCESS='\033[0;32m'
COLOR_WARNING='\033[0;33m'
NC='\033[0m'
MAGENTO_ROOT=/var/www/html
TMP_MAGENTO_DIR=/var/www/html-magento
MAGENTO_DIR_USER=www-data
WWW_DATA_ID=33
HOST_UID="${HOST_UID:-1000}"
HOST_GID="${HOST_GID:-1000}"
NEED_SETUP_CONFIG=0
MAGENTO_BASE_URL_SECURE_OPT=""
STATIC_JOBS_OPT=""
if [ -n "${STATIC_CONTENT_JOBS:-}" ]; then
    STATIC_JOBS_OPT="--jobs=${STATIC_CONTENT_JOBS}"
fi


export COMPOSER_MEMORY_LIMIT=-1
export COMPOSER_CACHE_DIR=/var/www/.composer/cache

# Composer cache
mkdir -p /var/www/.composer/cache
chown -R $MAGENTO_DIR_USER:$MAGENTO_DIR_USER /var/www/.composer
chmod -R 775 /var/www/.composer

# Wait for DB
echo -e "${COLOR_SUCCESS} Checking DB connection...${NC}"
countDB=0
until mysql -u "$MAGENTO_DATABASE_USER" -p"$MAGENTO_DATABASE_PASSWORD" -h "$MAGENTO_DATABASE_HOST" -P "$MAGENTO_DATABASE_PORT_NUMBER" -D "$MAGENTO_DATABASE_NAME" -e "SHOW TABLES;" >/dev/null 2>&1; do
    countDB=$((countDB + 1))
    if [ "$countDB" -gt 20 ]; then
        echo " Database not ready!"
        exit 1
    fi
    sleep 5
done
echo -e "${COLOR_SUCCESS} Database ready${NC}"

echo -e "${COLOR_SUCCESS}🔍 Checking OpenSearch...${NC}"

# Sanity check: vars obligatoires
: "${OPENSEARCH_HOST:?OPENSEARCH_HOST non défini}"
: "${OPENSEARCH_PORT_NUMBER:?OPENSEARCH_PORT_NUMBER non défini}"

MAX_WAIT_SECONDS="${OPENSEARCH_MAX_WAIT_SECONDS:-600}"
ELAPSED=0

while true; do
  RESP="$(curl -sS -m 2 -w ' HTTP_CODE:%{http_code}' "http://${OPENSEARCH_HOST}:${OPENSEARCH_PORT_NUMBER}/_cluster/health" || true)"

  CODE="${RESP##*HTTP_CODE:}"
  BODY="${RESP% HTTP_CODE:*}"

  if [ $((ELAPSED % 5)) -eq 0 ]; then
    echo "OpenSearch health code=${CODE} body=${BODY}"
  fi

  if printf '%s' "$BODY" | grep -q '"status"'; then
    echo -e "${COLOR_SUCCESS}✅ OpenSearch ready${NC}"
    break
  fi

  ELAPSED=$((ELAPSED+1))
  if [ "$ELAPSED" -ge "$MAX_WAIT_SECONDS" ]; then
    echo "❌ OpenSearch not ready after ${MAX_WAIT_SECONDS}s! Host=${OPENSEARCH_HOST} Port=${OPENSEARCH_PORT_NUMBER}"
    exit 1
  fi
  sleep 1
done

if [ ! -f $MAGENTO_ROOT/app/etc/config.php ] && [ ! -f $MAGENTO_ROOT/app/etc/env.php ]; then
    NEED_SETUP_CONFIG="1"
fi

#==========================================
# XDebug
#==========================================
if [[ "$XDEBUG_ENABLED" = "1" ]]; then
    echo "Configuring XDebug..."
    xdebugFile=/usr/local/etc/php/conf.d/docker-php-ext-xdebug.ini
    echo "xdebug.mode=debug" >>$xdebugFile
    echo "xdebug.idekey=PHPSTORM" >>$xdebugFile
    echo "xdebug.start_with_request=yes" >>$xdebugFile
fi

# ====================================================
# NGROK integration
# ====================================================
if [ "${NGROK^^}" = "YES" ]; then
    echo -e "${COLOR_SUCCESS} NGROK mode enabled — starting tunnel...${NC}"

    if [ -n "${NGROK_AUTHTOKEN}" ]; then
        rm -f /root/.config/ngrok/ngrok.yml
        ngrok config add-authtoken "${NGROK_AUTHTOKEN}"
    fi

    TARGET_HOST="magento-app"
    TARGET_PORT="8000"

    echo -e "${COLOR_SUCCESS} Starting ngrok tunnel to ${TARGET_HOST}:${TARGET_PORT} ...${NC}"

    nohup ngrok http http://${TARGET_HOST}:${TARGET_PORT} --log=stdout > /tmp/ngrok.log 2>&1 &

    echo -e "${COLOR_SUCCESS} Waiting for ngrok tunnel to be ready...${NC}"

    for i in $(seq 1 20); do
        NGROK_URL=$(curl -s http://127.0.0.1:4040/api/tunnels 2>/dev/null | grep -o '"public_url":"https:[^"]*' | cut -d\" -f4)
        if [ -n "$NGROK_URL" ]; then
            break
        fi
        sleep 1
    done

    if [ -z "$NGROK_URL" ]; then
        echo "Ngrok tunnel not found after 20s — fallback to localhost"
        MAGENTO_BASE_URL="http://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTP_PORT_NUMBER}/"
        MAGENTO_BASE_URL_SECURE="http://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTP_PORT_NUMBER}/"
    else
        echo -e "${COLOR_SUCCESS} Ngrok running at: $NGROK_URL${NC}"
        MAGENTO_BASE_URL="${NGROK_URL}/"
        MAGENTO_BASE_URL_SECURE="${NGROK_URL}/"
        MAGENTO_BASE_URL_SECURE_OPT="--base-url-secure=${MAGENTO_BASE_URL_SECURE}"
    fi

elif [ "$ENVIRONMENT" = "production" ]; then
    echo -e "${COLOR_SUCCESS} Production environment detected${NC}"
    MAGENTO_BASE_URL="http://${MAGENTO_HOST}/"
    MAGENTO_BASE_URL_SECURE="https://${MAGENTO_HOST}/"
    MAGENTO_BASE_URL_SECURE_OPT="--base-url-secure=${MAGENTO_BASE_URL_SECURE}"
else
    echo -e "${COLOR_SUCCESS} NGROK disabled — using local URLs${NC}"
    MAGENTO_BASE_URL="http://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTP_PORT_NUMBER}/"
    if [ "$MAGENTO_ENABLE_HTTPS" = "yes" ]; then
        echo -e "${COLOR_SUCCESS} HTTPS enabled${NC}"
        MAGENTO_BASE_URL_SECURE="https://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTPS_PORT_NUMBER}/"
        MAGENTO_BASE_URL_SECURE_OPT="--base-url-secure=${MAGENTO_BASE_URL_SECURE}"
    else
        echo -e "${COLOR_SUCCESS} HTTPS disabled${NC}"
        MAGENTO_BASE_URL_SECURE="http://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTP_PORT_NUMBER}/"
    fi
fi

if [ "$NEED_SETUP_CONFIG" -eq 1 ]; then
    echo -e "${COLOR_SUCCESS} Creating Magento project...${NC}"

    if [ ! -f "$MAGENTO_ROOT/composer.json" ] || ! grep -q '"name": *"magento/project-' "$MAGENTO_ROOT/composer.json"; then

        echo -e "${COLOR_SUCCESS}Installation dans $TMP_MAGENTO_DIR...${NC}"
        # Une install interrompue laisse le dossier non vide et composer refuse de repartir
        rm -rf "$TMP_MAGENTO_DIR"
        install -d -o $MAGENTO_DIR_USER -g $MAGENTO_DIR_USER "$TMP_MAGENTO_DIR"
        # create-project n'applique pas audit.ignore au filtrage des paquets : on cree
        # le projet sans installer, on y reporte l'exception posee globalement dans
        # l'image (source unique, cf. Dockerfile), puis on installe.
        gosu $MAGENTO_DIR_USER bash -lc "composer create-project --no-interaction --no-install --repository=https://repo.magento.com/ magento/project-community-edition=$MAGENTO_VERSION $TMP_MAGENTO_DIR"

        AUDIT_IGNORE="$(gosu $MAGENTO_DIR_USER composer config -g audit.ignore 2>/dev/null || true)"
        [ -z "$AUDIT_IGNORE" ] && AUDIT_IGNORE='{}'
        gosu $MAGENTO_DIR_USER composer config -d "$TMP_MAGENTO_DIR" --json audit.ignore "$AUDIT_IGNORE"
        gosu $MAGENTO_DIR_USER composer install -d "$TMP_MAGENTO_DIR" --no-interaction

        echo -e "${COLOR_SUCCESS} Copie des fichiers Magento vers $MAGENTO_ROOT...${NC}"
        rsync -a --remove-source-files $TMP_MAGENTO_DIR/ $MAGENTO_ROOT/
        rm -rf $TMP_MAGENTO_DIR

        chmod +x $MAGENTO_ROOT/bin/magento
        echo -e "${COLOR_SUCCESS} Correction des permissions...${NC}"
        mkdir -p $MAGENTO_ROOT/var/log
        chown -R $MAGENTO_DIR_USER:$MAGENTO_DIR_USER $MAGENTO_ROOT
        find $MAGENTO_ROOT -type d -exec chmod 755 {} + || echo -e "${COLOR_WARNING}WARN: chmod partiel sur $MAGENTO_ROOT (repertoires)${NC}"
        find $MAGENTO_ROOT -type f -exec chmod 644 {} + || echo -e "${COLOR_WARNING}WARN: chmod partiel sur $MAGENTO_ROOT (fichiers)${NC}"
    else
        echo -e "${COLOR_SUCCESS} Magento project already exists, keep going...${NC}"
    fi

    echo -e "${COLOR_SUCCESS} Running setup:install...${NC}"

    rm -f "$MAGENTO_ROOT/app/etc/config.php"

    gosu $MAGENTO_DIR_USER bash -lc "chmod +x $MAGENTO_ROOT/bin/magento"

   #==========================================
   # VCS AUTHENTICATION
   #==========================================
   printf "Set composer http-basic $GITLAB_API_TOKEN\n"
   gosu $MAGENTO_DIR_USER composer config http-basic.gitlab.hipay.org "x-access-token" "$GITLAB_API_TOKEN"

   printf "Set composer GITHUB http-basic $GITHUB_API_TOKEN\n"
   gosu $MAGENTO_DIR_USER composer config -g github-oauth.github.com $GITHUB_API_TOKEN

   gosu $MAGENTO_DIR_USER composer config repositories.magento composer https://repo.magento.com

   OLDIFS=$IFS
   IFS=','
   read -r -a CUSTOM_REPOSITORIES <<<"$CUSTOM_REPOSITORIES"
   read -r -a CUSTOM_PACKAGES <<<"$CUSTOM_PACKAGES"
   read -r -a CUSTOM_MODULES <<<"$CUSTOM_MODULES"
   read -r -a HIPAY_PACKAGES <<<"$HIPAY_PACKAGES"
   IFS=$OLDIFS

   # Add custom repositories
   if [ ! ${#CUSTOM_REPOSITORIES[*]} = 0 ]; then
       cnt_repo=$((${#CUSTOM_REPOSITORIES[*]} - 1))
       for i in $(seq 0 $cnt_repo); do
           j=$(($i + 100))
           repo="$(echo ${CUSTOM_REPOSITORIES[$i]} | sed 's/^[ \t]*//;s/[ \t]*$//')"
           printf "\nAdd Repository $repo to composer.json"
           gosu $MAGENTO_DIR_USER composer config repositories.$j $repo
       done
   fi

   # Add required packages
   if [ ! ${#CUSTOM_PACKAGES[*]} = 0 ]; then
       cnt_package=$((${#CUSTOM_PACKAGES[*]} - 1))
       for i in $(seq 0 $cnt_package); do
           package=$(echo ${CUSTOM_PACKAGES[$i]} | sed 's/^[ \t]*//;s/[ \t]*$//')
           printf "\nInstall package $package"
           gosu $MAGENTO_DIR_USER composer require $package -n
       done
   fi

   CUSTOM_MODULES_TO_ENABLE=""
   if [ ! ${#CUSTOM_MODULES[*]} = 0 ]; then
       cnt_module=$((${#CUSTOM_MODULES[*]} - 1))
       for i in $(seq 0 $cnt_module); do
           module=$(echo ${CUSTOM_MODULES[$i]} | sed 's/^[ \t]*//;s/[ \t]*$//')
           CUSTOM_MODULES_TO_ENABLE="$CUSTOM_MODULES_TO_ENABLE $module"
       done
   fi

    echo -e "${COLOR_SUCCESS} Installing Magento...${NC}"
    echo -e "${COLOR_SUCCESS} Base URL: ${MAGENTO_BASE_URL}${NC}"
    echo -e "${COLOR_SUCCESS} Base URL secure: ${MAGENTO_BASE_URL_SECURE}${NC}"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && \
        bin/magento setup:install \
            --base-url=${MAGENTO_BASE_URL} \
            ${MAGENTO_BASE_URL_SECURE_OPT} \
            --use-secure=1 \
            --use-secure-admin=1 \
            --db-host=$MAGENTO_DATABASE_HOST \
            --db-name=$MAGENTO_DATABASE_NAME \
            --db-user=$MAGENTO_DATABASE_USER \
            --db-password=$MAGENTO_DATABASE_PASSWORD \
            --backend-frontname=admin \
            --admin-firstname=Admin \
            --admin-lastname=User \
            --admin-email=$MAGENTO_EMAIL \
            --admin-user=$MAGENTO_USERNAME \
            --admin-password=$MAGENTO_PASSWORD \
            --language=en_US \
            --currency=EUR \
            --timezone=Europe/Paris \
            --use-rewrites=1 \
            --search-engine=opensearch \
            --opensearch-host=${OPENSEARCH_HOST} \
            --opensearch-port=${OPENSEARCH_PORT_NUMBER}"


    echo -e "${COLOR_SUCCESS} Magento installé avec succès${NC}"


   if [ ! ${#HIPAY_PACKAGES[*]} = 0 ]; then
       cnt_package=$((${#HIPAY_PACKAGES[*]} - 1))
       for i in $(seq 0 $cnt_package); do
           package=$(echo ${HIPAY_PACKAGES[$i]} | sed 's/^[ \t]*//;s/[ \t]*$//')
           printf "\nInstall package $package"
           gosu $MAGENTO_DIR_USER composer require $package -n
       done
   fi

    echo -e "${COLOR_SUCCESS} Activation module HiPay...${NC}"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && \
        bin/magento module:enable HiPay_FullserviceMagento $CUSTOM_MODULES_TO_ENABLE "

    # =====================================================
    #           INSTALLING HIPAY MODULE (Sample Data)
    # =====================================================
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    printf "\n${COLOR_SUCCESS}     INSTALLING HIPAY MODULE             ${NC}\n"
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"

    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && \
      composer require -n \
        magento/module-bundle-sample-data \
        magento/module-theme-sample-data \
        magento/module-widget-sample-data \
        magento/module-catalog-sample-data \
        magento/module-cms-sample-data \
        magento/module-tax-sample-data && \
      bin/magento module:enable \
        Magento_BundleSampleData \
        Magento_ThemeSampleData \
        Magento_CatalogSampleData \
        Magento_CmsSampleData \
        Magento_TaxSampleData && \
      bin/magento config:set dev/static/sign 0 && \
      bin/magento config:set twofactorauth/general/enable 0 && \
      bin/magento setup:static-content:deploy -f $STATIC_JOBS_OPT fr_FR en_US && \
      bin/magento setup:upgrade && \
      bin/magento setup:di:compile && \
      bin/magento index:reindex  && \
      bin/magento cache:flush"

    # =====================================================
    #           CONFIGURING HIPAY CREDENTIALS
    # =====================================================
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    printf "\n${COLOR_SUCCESS}     CONFIGURING HIPAY CREDENTIAL        ${NC}\n"
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    echo -e "${COLOR_SUCCESS}== Dump variables HiPay ==${NC}"
    echo "HIPAY_API_USER_TEST=${HIPAY_API_USER_TEST}"
    echo "HIPAY_API_PASSWORD_TEST=${HIPAY_API_PASSWORD_TEST}"
    echo "HIPAY_SECRET_PASSPHRASE_TEST=${HIPAY_SECRET_PASSPHRASE_TEST}"
    echo "HIPAY_TOKENJS_USERNAME_TEST=${HIPAY_TOKENJS_USERNAME_TEST}"
    echo "HIPAY_TOKENJS_PUBLICKEY_TEST=${HIPAY_TOKENJS_PUBLICKEY_TEST}"
    echo "HIPAY_APPLEPAY_USERNAME_TEST=${HIPAY_APPLEPAY_USERNAME_TEST}"
    echo "HIPAY_APPLEPAY_PASSWORD_TEST=${HIPAY_APPLEPAY_PASSWORD_TEST}"
    echo "HIPAY_APPLEPAY_SECRET_PASSPHRASE_TEST=${HIPAY_APPLEPAY_SECRET_PASSPHRASE_TEST}"
    echo "HIPAY_APPLEPAY_TOKENJS_USERNAME_TEST=${HIPAY_APPLEPAY_TOKENJS_USERNAME_TEST}"
    echo "HIPAY_APPLEPAY_TOKENJS_PUBLICKEY_TEST=${HIPAY_APPLEPAY_TOKENJS_PUBLICKEY_TEST}"


    # === CONFIGURING HIPAY CREDENTIALS (bin/magento direct) ===
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials/api_username_test '$HIPAY_API_USER_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials/api_password_test '$HIPAY_API_PASSWORD_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials/secret_passphrase_test '$HIPAY_SECRET_PASSPHRASE_TEST'"

    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_moto/api_username_test '$HIPAY_API_USER_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_moto/api_password_test '$HIPAY_API_PASSWORD_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_moto/secret_passphrase_test '$HIPAY_SECRET_PASSPHRASE_TEST'"

    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_tokenjs/api_username_test '$HIPAY_TOKENJS_USERNAME_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_tokenjs/api_password_test '$HIPAY_TOKENJS_PUBLICKEY_TEST'"

    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_applepay/api_username_test '$HIPAY_APPLEPAY_USERNAME_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_applepay/api_password_test '$HIPAY_APPLEPAY_PASSWORD_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_applepay/secret_passphrase_test '$HIPAY_APPLEPAY_SECRET_PASSPHRASE_TEST'"

    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_applepay_tokenjs/api_username_test '$HIPAY_APPLEPAY_TOKENJS_USERNAME_TEST'"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials_applepay_tokenjs/api_password_test '$HIPAY_APPLEPAY_TOKENJS_PUBLICKEY_TEST'"

    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/hipay_credentials/hashing_algorithm_test 'SHA512'"
    if [ "$ENVIRONMENT" = "development" ]; then
        gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set hipay/configurations/send_notification_url 0"
    fi


    # =====================================================
    #           ACTIVATE PAYMENT METHODS
    # =====================================================
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    printf "\n${COLOR_SUCCESS}         ACTIVATE PAYMENT METHODS        ${NC}\n"
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"

    methods=$(echo "$ACTIVE_METHODS" | tr "," "\n")
    for code in $methods; do
        printf "\n"
        gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set payment/$code/active 1"
        gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set payment/$code/debug 1"
        gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set payment/$code/env stage"
        printf "${COLOR_SUCCESS} Method $code is activated in test mode ${NC}\n"
    done

    # =====================================================
    #           FINAL MAGENTO CONFIG
    # =====================================================
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    printf "\n${COLOR_SUCCESS}         FINAL MAGENTO CONFIG        ${NC}\n"
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set currency/options/base EUR"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set currency/options/default EUR"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set admin/security/admin_account_sharing 1"
    gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && bin/magento config:set admin/security/session_lifetime 31536000"

    printf "${COLOR_SUCCESS} Default currency set to EUR${NC}\n"

    PREFIX_STORE1=${PREFIX_STORE1:-$RANDOM$RANDOM}
    TABLE="${MAGE_DB_PREFIX}sequence_order_1"

    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"
    printf "\n${COLOR_SUCCESS}        UPDATE SEQUENCE ORDER            ${NC}\n"
    printf "\n${COLOR_SUCCESS} ======================================= ${NC}\n"

    mysql -h "$MAGENTO_DATABASE_HOST" -P "$MAGENTO_DATABASE_PORT_NUMBER" \
          -u "$MAGENTO_DATABASE_USER" -p"$MAGENTO_DATABASE_PASSWORD" \
          "$MAGENTO_DATABASE_NAME" \
          -e "INSERT INTO \`${TABLE}\` (sequence_value) VALUES (${PREFIX_STORE1});"

    printf "${COLOR_SUCCESS} Order sequence is ${PREFIX_STORE1}${NC}\n"

fi

if [ "$HOST_UID" != "$WWW_DATA_ID" ] || [ "$HOST_GID" != "$WWW_DATA_ID" ]; then
    echo -e "${COLOR_SUCCESS} Fix ownership (host user $HOST_UID:$HOST_GID)${NC}"
    getent group "$HOST_GID" >/dev/null 2>&1 || groupadd -g "$HOST_GID" hostgroup || true
    id -u "$HOST_UID" >/dev/null 2>&1 || useradd -u "$HOST_UID" -g "$HOST_GID" -M -s /usr/sbin/nologin hostuser || true

    chown -R "$HOST_UID:$HOST_GID" "$MAGENTO_ROOT"
fi

if [ "$ENVIRONMENT" = "production" ]; then
    mkdir -p "$MAGENTO_ROOT/var/session"
fi

RUNTIME_DIRS=(
  "$MAGENTO_ROOT/var"
  "$MAGENTO_ROOT/generated"
  "$MAGENTO_ROOT/pub/static"
  "$MAGENTO_ROOT/pub/media"
)

chown -R "$MAGENTO_DIR_USER:$MAGENTO_DIR_USER" "${RUNTIME_DIRS[@]}"

for d in "${RUNTIME_DIRS[@]}"; do
  find "$d" -type d -exec chmod 2775 {} + || echo -e "${COLOR_WARNING}WARN: chmod partiel sur $d (repertoires)${NC}"
  find "$d" -type f -exec chmod 664 {} + || echo -e "${COLOR_WARNING}WARN: chmod partiel sur $d (fichiers)${NC}"
done


echo -e "${COLOR_SUCCESS} Ownership & permissions fixed${NC}"

if [ -f "$MAGENTO_ROOT/auth.json" ]; then
  install -d -m 775 -o $MAGENTO_DIR_USER -g $MAGENTO_DIR_USER /var/www/.composer
  mv -f "$MAGENTO_ROOT/auth.json" /var/www/.composer/auth.json
  chown $MAGENTO_DIR_USER:$MAGENTO_DIR_USER /var/www/.composer/auth.json
  chmod 600 /var/www/.composer/auth.json
fi

gosu $MAGENTO_DIR_USER bash -lc "cd $MAGENTO_ROOT && \
      bin/magento cache:flush"

URL_FRONT="http://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTP_PORT_NUMBER}"
URL_BACK="http://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTP_PORT_NUMBER}/admin"
if [ "$MAGENTO_ENABLE_HTTPS" = "yes" ]; then
    URL_FRONT="https://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTPS_PORT_NUMBER}"
    URL_BACK="https://${MAGENTO_HOST}:${MAGENTO_EXTERNAL_HTTPS_PORT_NUMBER}/admin"
fi
printf "${COLOR_SUCCESS}                                                                                            ${NC}\n"
printf "${COLOR_SUCCESS}    |======================================================================                 ${NC}\n"
printf "${COLOR_SUCCESS}    |                                                                                       ${NC}\n"
printf "${COLOR_SUCCESS}    |               DOCKER MAGENTO TO HIPAY ${ENVIRONMENT} IS UP                            ${NC}\n"
printf "${COLOR_SUCCESS}    |                                                                                       ${NC}\n"
printf "${COLOR_SUCCESS}    |   URL FRONT       : ${URL_FRONT}                                                      ${NC}\n"
printf "${COLOR_SUCCESS}    |   URL BACK        : ${URL_BACK}                                                       ${NC}\n"
printf "${COLOR_SUCCESS}    |                                                                                       ${NC}\n"
printf "${COLOR_SUCCESS}    |   PHP VERSION     : $(php -r 'echo PHP_VERSION;')                                     ${NC}\n"
printf "${COLOR_SUCCESS}    |   MAGENTO VERSION : $(grep -Po '"version": "\K.*(?=")' $MAGENTO_ROOT/composer.json)   ${NC}\n"
printf "${COLOR_SUCCESS}    |======================================================================                 ${NC}\n"

if [ "${NGROK^^}" = "YES" ] && [ -n "${NGROK_URL}" ]; then
  echo -e "${COLOR_SUCCESS} Ngrok public URL: ${NGROK_URL}${NC}"
  echo -e "${COLOR_SUCCESS} Admin: ${NGROK_URL}/admin${NC}"
fi
echo -e "${COLOR_SUCCESS} Magento + HiPay prêt !${NC}"

# ====================================================
# MAGENTO CRON CONFIGURATION
# ====================================================
echo -e "${COLOR_SUCCESS} Configuring Magento cron...${NC}"
mkdir -p "$MAGENTO_ROOT/var/log"
chown -R $MAGENTO_DIR_USER:$MAGENTO_DIR_USER "$MAGENTO_ROOT/var/log"
chmod -R 775 "$MAGENTO_ROOT/var/log"

CRON_LOG_FILE="$MAGENTO_ROOT/var/log/magento.cron.log"
touch "$CRON_LOG_FILE"
chown $MAGENTO_DIR_USER:$MAGENTO_DIR_USER "$CRON_LOG_FILE"
chmod 664 "$CRON_LOG_FILE"

PHP_BIN=$(which php)
if [ -z "$PHP_BIN" ]; then
    PHP_BIN="/usr/local/bin/php"
fi

CRON_FILE="/etc/cron.d/magento"
echo "* * * * * $MAGENTO_DIR_USER cd $MAGENTO_ROOT && $PHP_BIN bin/magento cron:run 2>&1 | grep -v \"Ran jobs by schedule\" >> $CRON_LOG_FILE" > "$CRON_FILE"
chmod 0644 "$CRON_FILE"

mkdir -p /var/spool/cron/crontabs
chmod 755 /var/spool/cron/crontabs

echo -e "${COLOR_SUCCESS} Starting cron service...${NC}"
if ! service cron start 2>/dev/null; then
    echo -e "${COLOR_SUCCESS} Starting cron daemon directly...${NC}"
    cron
fi

sleep 2
if pgrep -x cron > /dev/null || pgrep -x crond > /dev/null; then
    echo -e "${COLOR_SUCCESS} Cron service is running${NC}"
    echo -e "${COLOR_SUCCESS} Cron configuration:${NC}"
    cat "$CRON_FILE"
else
    echo -e "${COLOR_SUCCESS} Warning: Cron service may not be running properly${NC}"
    echo -e "${COLOR_SUCCESS} Starting cron in background as fallback...${NC}"
    cron
fi

echo -e "${COLOR_SUCCESS} Magento cron configured and started${NC}"
echo -e "${COLOR_SUCCESS} Cron log file: $CRON_LOG_FILE${NC}"
echo -e "${COLOR_SUCCESS} To check cron logs: tail -f $CRON_LOG_FILE${NC}"

exec php-fpm -F
