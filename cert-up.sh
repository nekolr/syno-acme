#!/bin/bash

# path of this script
BASE_ROOT=$(cd "$(dirname "$0")" && pwd)
# date time
DATE_TIME=$(date +%Y%m%d%H%M%S)
# base crt path
CRT_BASE_PATH="/usr/syno/etc/certificate"
PKG_CRT_BASE_PATH="/usr/local/etc/certificate"
ACME_BIN_PATH="${BASE_ROOT}/acme.sh"
TEMP_PATH="${BASE_ROOT}/temp"
CRT_PATH_NAME=""
CRT_PATH=""

FIND_MAJORVERSION_FILE="/etc/VERSION"
FIND_MAJORVERSION_STR='majorversion="7"'
DEFAULT_HTTP_PROXY_URL="127.0.0.1:10809"

initCertPath () {
  local default_file="${CRT_BASE_PATH}/_archive/DEFAULT"
  if [ ! -s "${default_file}" ]; then
    echo "[ERR] ${default_file} missing or empty (must run as root on DSM)"
    return 1
  fi
  CRT_PATH_NAME=$(tr -d '\r\n[:space:]' < "${default_file}")
  if [ -z "${CRT_PATH_NAME}" ]; then
    echo "[ERR] empty archive name in ${default_file}"
    return 1
  fi
  CRT_PATH="${CRT_BASE_PATH}/_archive/${CRT_PATH_NAME}"
  if [ ! -d "${CRT_PATH}" ]; then
    echo "[ERR] certificate archive dir not found: ${CRT_PATH}"
    return 1
  fi
  return 0
}

loadConfig () {
  local mode="${1:-update}"
  local config_file="${BASE_ROOT}/config"
  if [ ! -f "${config_file}" ]; then
    echo "[ERR] config file not found: ${config_file}"
    return 1
  fi
  cd "${BASE_ROOT}" || return 1
  if grep -q $'\r' "${config_file}" 2>/dev/null; then
    echo "[WRN] ${config_file} contains CRLF line endings; stripping CR at runtime (please convert to LF)"
    # shellcheck disable=SC1090
    source <(tr -d '\r' < "${config_file}")
  else
    # shellcheck disable=SC1090
    source "${config_file}"
  fi
  if [ $? -ne 0 ]; then
    echo "[ERR] failed to load ${config_file}"
    return 1
  fi

  # 证书私钥类型与长度，默认 ec-384；白名单与 config 注释保持一致（Let's Encrypt 不支持 ec-521）
  KEY_LENGTH=${KEY_LENGTH:-ec-384}
  case "${KEY_LENGTH}" in
    ec-384|ec-256|2048|3072|4096) ;;
    *)
      echo "[ERR] unsupported KEY_LENGTH='${KEY_LENGTH}' (expected: ec-384, ec-256, 2048, 3072, 4096)"
      return 1
      ;;
  esac

  # 兼容历史 config：未定义 HTTP_PROXY_URL 时沿用历史默认代理，显式设为空字符串则直连
  if [ -z "${HTTP_PROXY_URL+x}" ]; then
    HTTP_PROXY_URL="${DEFAULT_HTTP_PROXY_URL}"
  fi

  if [ "${mode}" = "update" ]; then
    if [ -z "${DOMAIN}" ] || [ "${DOMAIN}" = "your_domain" ]; then
      echo "[ERR] invalid or empty DOMAIN in ${config_file}"
      return 1
    fi
    if [ -z "${DNS}" ] || [ "${DNS}" = "dns_xxx" ]; then
      echo "[ERR] invalid or empty DNS in ${config_file}"
      return 1
    fi
    if [ -z "${DNS_SLEEP}" ]; then
      echo "[ERR] empty DNS_SLEEP in ${config_file}"
      return 1
    fi
    if [ -z "${CERT_SERVER}" ]; then
      echo "[ERR] empty CERT_SERVER in ${config_file}"
      return 1
    fi
  fi
  return 0
}

pruneBackups () {
  local keep="${BACKUP_KEEP_COUNT:-12}"
  case "${keep}" in
    ''|*[!0-9]*) keep=12 ;;
  esac
  if [ "${keep}" -le 0 ]; then
    return 0
  fi
  local latest_path=""
  if [ -f "${BASE_ROOT}/backup/latest" ]; then
    latest_path=$(cat "${BASE_ROOT}/backup/latest")
  fi
  local count=0
  local dir
  while IFS= read -r dir; do
    [ -z "${dir}" ] && continue
    count=$((count + 1))
    if [ "${count}" -gt "${keep}" ]; then
      local full_dir="${BASE_ROOT}/backup/${dir}"
      if [ -n "${latest_path}" ] && [ "${full_dir}" = "${latest_path}" ]; then
        continue
      fi
      echo "prune old backup: ${full_dir}"
      rm -rf "${full_dir}"
    fi
  done < <(ls -1r "${BASE_ROOT}/backup" 2>/dev/null | grep -E '^[0-9]{14}$')
}

backupCrt () {
  local tag="${1:-update}"
  echo 'begin backupCrt'
  BACKUP_PATH="${BASE_ROOT}/backup/${DATE_TIME}"
  mkdir -p "${BACKUP_PATH}"
  if [ $? -ne 0 ]; then
    echo "[ERR] cannot create backup dir ${BACKUP_PATH}"
    return 1
  fi
  # 主证书目录是 revertCrt 的唯一依据，使用 cp -a 保留权限/属主/符号链接，复制失败必须中止
  cp -a "${CRT_BASE_PATH}" "${BACKUP_PATH}"
  if [ $? -ne 0 ] || [ ! -d "${BACKUP_PATH}/certificate" ]; then
    echo "[ERR] backup ${CRT_BASE_PATH} failed"
    return 1
  fi
  # 套件证书目录在没装相关套件时可能不存在，此时跳过
  if [ -d "${PKG_CRT_BASE_PATH}" ]; then
    cp -a "${PKG_CRT_BASE_PATH}" "${BACKUP_PATH}/package_cert"
    if [ $? -ne 0 ]; then
      echo "[ERR] backup ${PKG_CRT_BASE_PATH} failed"
      return 1
    fi
  else
    echo "[WRN] ${PKG_CRT_BASE_PATH} not found, skip package cert backup"
  fi
  # 归档上一次 acme.sh 日志，避免本次 --force --log 覆盖后无法排障
  if [ -f "${ACME_BIN_PATH}/acme.sh.log" ]; then
    cp -a "${ACME_BIN_PATH}/acme.sh.log" "${BACKUP_PATH}/acme.sh.log" 2>/dev/null || true
  fi
  # 只有备份完整才更新指针；deploy 模式写入独立指针，避免覆盖 update 前的干净 latest
  if [ "${tag}" = "deploy" ]; then
    echo "${BACKUP_PATH}" > "${BASE_ROOT}/backup/latest-deploy"
  else
    echo "${BACKUP_PATH}" > "${BASE_ROOT}/backup/latest"
  fi
  pruneBackups
  echo 'done backupCrt'
  return 0
}

versionLt () { test "$(echo "$@" | tr " " "\n" | sort -rV | head -n 1)" != "$1"; }

# 下载/解包阶段失败：已有可用的 acme.sh 就继续用旧版，没有才中止
acmeDownloadFailed () {
  cd "${BASE_ROOT}" || true
  rm -rf "${TEMP_PATH}"
  if [ -f "${ACME_SH_FILE}" ]; then
    echo '[WRN] acme.sh upgrade skipped, keep current installation'
    return 0
  fi
  echo '[ERR] acme.sh not installed and download failed'
  return 1
}

installAcme () {
  ALLOW_INSTALL=false
  ACME_SH_FILE="${ACME_BIN_PATH}/acme.sh"

  WGET_PROXY_ARGS=()
  CURL_PROXY_ARGS=()
  if [ -n "${HTTP_PROXY_URL}" ]; then
    PROXY_WITH_SCHEME="${HTTP_PROXY_URL}"
    case "${PROXY_WITH_SCHEME}" in
      http://*|https://*|socks*) ;;
      *) PROXY_WITH_SCHEME="http://${PROXY_WITH_SCHEME}" ;;
    esac
    WGET_PROXY_ARGS=(-e "http_proxy=${PROXY_WITH_SCHEME}" -e "https_proxy=${PROXY_WITH_SCHEME}")
    CURL_PROXY_ARGS=(-x "${HTTP_PROXY_URL}")
  fi

  # 查询地址是 https，同时设置 http_proxy / https_proxy（配置为空时直连）
  ACME_SH_NEW_VERSION=$(wget "${WGET_PROXY_ARGS[@]}" -qO- -t1 -T5 "https://api.github.com/repos/acmesh-official/acme.sh/releases/latest" | grep "tag_name" | head -n 1 | awk -F ":" '{print $2}' | sed 's/\"//g;s/,//g;s/ //g')
  ACME_SH_ADDRESS="https://github.com/acmesh-official/acme.sh/archive/${ACME_SH_NEW_VERSION}.tar.gz"

  if [ -z "${ACME_SH_NEW_VERSION}" ]; then
    if [ -f "${ACME_SH_FILE}" ]; then
      echo '[WRN] unable to get new version number, keep current installation'
      return 0
    fi
    echo '[WRN] unable to query latest release version, fallback to acme.sh master archive'
    ACME_SH_ADDRESS="https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.tar.gz"
    ALLOW_INSTALL=true
  elif [ ! -f "${ACME_SH_FILE}" ]; then
    ALLOW_INSTALL=true
    echo 'acme not installed, start install'
  else
    ACME_SH_VERSION=$(grep '^VER=' "${ACME_SH_FILE}" | head -n 1 | awk -F "=" '{print $2}' | sed 's/\"//g;s/,//g;s/ //g')
    if [ -z "${ACME_SH_VERSION}" ] || versionLt "${ACME_SH_VERSION}" "${ACME_SH_NEW_VERSION}"; then
      ALLOW_INSTALL=true
      echo 'acme has a new version, start updating'
    else
      echo 'skip acme installation'
    fi
  fi

  if [ "${ALLOW_INSTALL}" = "true" ]; then
    echo 'in progress...'
    rm -rf "${TEMP_PATH}"
    mkdir -p "${TEMP_PATH}" && cd "${TEMP_PATH}"
    if [ $? -ne 0 ]; then
      echo "[ERR] cannot prepare temp dir ${TEMP_PATH}"
      acmeDownloadFailed
      return $?
    fi
    echo 'begin downloading acme.sh tool...'
    SRC_TAR_NAME="acme.sh.tar.gz"
    # -f 让 HTTP 错误返回非零；增加超时避免计划任务挂死
    curl "${CURL_PROXY_ARGS[@]}" -f -L --connect-timeout 15 --max-time 120 -o "${SRC_TAR_NAME}" "${ACME_SH_ADDRESS}"
    if [ $? -ne 0 ] || [ ! -s "${SRC_TAR_NAME}" ]; then
      echo '[ERR] download acme.sh failed'
      acmeDownloadFailed
      return $?
    fi
    # 过滤目录项以规避部分 tar 版本输出 pax_global_header
    SRC_NAME=$(tar -tzf "${SRC_TAR_NAME}" | grep '/$' | head -n 1 | cut -f1 -d"/")
    if [ -z "${SRC_NAME}" ]; then
      echo '[ERR] invalid acme.sh tarball'
      acmeDownloadFailed
      return $?
    fi
    tar zxvf "${SRC_TAR_NAME}"
    if [ $? -ne 0 ] || [ ! -f "${SRC_NAME}/acme.sh" ]; then
      echo '[ERR] extract acme.sh tarball failed'
      acmeDownloadFailed
      return $?
    fi
    echo 'begin installing acme.sh tool...'
    cd "${SRC_NAME}" || { acmeDownloadFailed; return $?; }
    ./acme.sh --install --nocron --home "${ACME_BIN_PATH}"
    local install_rc=$?
    cd "${BASE_ROOT}" || true
    rm -rf "${TEMP_PATH}"
    if [ ${install_rc} -ne 0 ]; then
      # 探测旧版是否仍可执行，避免单次升级失败直接放弃整月续期
      if [ -f "${ACME_SH_FILE}" ] && "${ACME_SH_FILE}" --version >/dev/null 2>&1; then
        echo '[WRN] acme.sh --install failed, but existing installation is still usable; continuing'
        return 0
      fi
      echo '[ERR] acme.sh --install failed and no usable acme.sh remains'
      return 1
    fi
    echo 'done installAcme'
  fi
  return 0
}

generateCrt () {
  echo 'begin generateCrt'
  case "${KEY_LENGTH}" in
    ec-*) INSTALLCERT_ECC_FLAG="--ecc" ;;
    *)    INSTALLCERT_ECC_FLAG="" ;;
  esac
  echo "key length: ${KEY_LENGTH}"

  if [ ! -f "${ACME_BIN_PATH}/acme.sh.env" ]; then
    echo "[ERR] ${ACME_BIN_PATH}/acme.sh.env not found"
    return 1
  fi
  # 先加载 acme.sh.env 确保 LE_WORKING_DIR 生效，再执行 ZeroSSL 账号注册与签发
  # shellcheck disable=SC1090
  source "${ACME_BIN_PATH}/acme.sh.env"

  # add register zerossl account
  if [ "${CERT_SERVER}" = "zerossl" ]; then
    echo 'register zerossl account'
    "${ACME_BIN_PATH}/acme.sh" --register-account -m "${ACCOUNT_EMAIL}" --server zerossl
    if [ $? -ne 0 ]; then
      echo '[ERR] acme.sh --register-account (zerossl) failed'
      return 1
    fi
  fi

  echo 'begin updating default cert by acme.sh tool'
  "${ACME_BIN_PATH}/acme.sh" --force --log --issue --server "${CERT_SERVER}" \
    --keylength "${KEY_LENGTH}" \
    --dns "${DNS}" --dnssleep "${DNS_SLEEP}" -d "${DOMAIN}" -d "*.${DOMAIN}"
  if [ $? -ne 0 ]; then
    echo '[ERR] acme.sh --issue failed'
    echo '[ERR] note: if KEY_LENGTH changed, acme.sh may have already rotated its internal domain key'
    echo "[ERR] do NOT run 'acme.sh --installcert' manually; fix the issue and re-run '$0 update'"
    return 1
  fi

  # 仅当 _archive 目录已有 chain.pem 时同步更新它，避免创建 DSM 不期望的文件
  CA_FILE_ARGS=()
  if [ -f "${CRT_PATH}/chain.pem" ]; then
    CA_FILE_ARGS=(--ca-file "${CRT_PATH}/chain.pem")
  fi

  "${ACME_BIN_PATH}/acme.sh" --force --installcert -d "${DOMAIN}" -d "*.${DOMAIN}" \
    --certpath "${CRT_PATH}/cert.pem" \
    --key-file "${CRT_PATH}/privkey.pem" \
    --fullchain-file "${CRT_PATH}/fullchain.pem" \
    "${CA_FILE_ARGS[@]}" \
    ${INSTALLCERT_ECC_FLAG}
  if [ $? -ne 0 ]; then
    echo '[ERR] acme.sh --installcert failed, cert dir may be half-written'
    echo "begin revert"
    revertCrt
    return 1
  fi

  if [ -s "${CRT_PATH}/cert.pem" ]; then
    echo 'done generateCrt'
    return 0
  else
    echo '[ERR] fail to generateCrt'
    echo "begin revert"
    revertCrt
    return 1
  fi
}

updateService () {
  echo 'begin updateService'
  echo 'cp cert path to des'
  # DSM 7 默认不再提供 python2，按优先级自动探测可用解释器
  PY_BIN=""
  for candidate in python3 python python2 /usr/bin/python3 /usr/local/bin/python3; do
    if command -v "${candidate}" >/dev/null 2>&1; then
      PY_BIN=$(command -v "${candidate}")
      break
    fi
  done
  if [ -z "${PY_BIN}" ]; then
    echo '[ERR] no python interpreter found, cert was issued but NOT deployed to services'
    echo "[ERR] install the Python 3 package from Package Center, then run '$0 deploy'"
    return 1
  fi
  echo "using interpreter: ${PY_BIN}"
  PYTHONIOENCODING=utf-8 PYTHONUTF8=1 "${PY_BIN}" "${BASE_ROOT}/crt_cp.py" "${CRT_PATH_NAME}"
  if [ $? -ne 0 ]; then
    echo '[ERR] crt_cp.py failed, cert was issued but NOT deployed to services'
    return 1
  fi
  echo 'done updateService'
  return 0
}

reloadWebService () {
  echo 'begin reloadWebService'
  echo 'reloading new cert...'
  if [ -f "${FIND_MAJORVERSION_FILE}" ] && grep -q "${FIND_MAJORVERSION_STR}" "${FIND_MAJORVERSION_FILE}"; then
    echo "MajorVersion = 7"
    local synow3tool_bin="/usr/syno/bin/synow3tool"
    if [ ! -x "${synow3tool_bin}" ]; then
      synow3tool_bin=$(command -v synow3tool 2>/dev/null)
    fi
    if [ -z "${synow3tool_bin}" ]; then
      echo '[ERR] synow3tool not found'
      return 1
    fi
    local systemctl_bin="/bin/systemctl"
    if [ ! -x "${systemctl_bin}" ]; then
      systemctl_bin=$(command -v systemctl 2>/dev/null)
    fi
    if [ -z "${systemctl_bin}" ]; then
      echo '[ERR] systemctl not found'
      return 1
    fi
    "${synow3tool_bin}" --gen-all && "${systemctl_bin}" reload nginx
    if [ $? -ne 0 ]; then
      echo '[ERR] synow3tool --gen-all or systemctl reload nginx failed'
      return 1
    fi
    echo "MajorVersion = 7, no need to reload apache"
  else
    echo "MajorVersion < 7"
    /usr/syno/etc/rc.sysv/nginx.sh reload
    if [ $? -ne 0 ]; then
      echo '[ERR] nginx.sh reload failed'
      return 1
    fi
    echo 'reloading Apache on DSM 6.x'
    stop pkg-apache22
    start pkg-apache22
    reload pkg-apache22
  fi
  echo 'done reloadWebService'
  return 0
}

revertCrt () {
  echo 'begin revertCrt'
  local target_ts="${1:-}"
  if [ -n "${target_ts}" ]; then
    case "${target_ts}" in
      *[!0-9]*)
        echo "[ERR] invalid backup timestamp: ${target_ts}"
        return 1
        ;;
    esac
    BACKUP_PATH="${BASE_ROOT}/backup/${target_ts}"
  else
    if [ ! -s "${BASE_ROOT}/backup/latest" ]; then
      echo "[ERR] ${BASE_ROOT}/backup/latest not found or empty"
      return 1
    fi
    BACKUP_PATH=$(tr -d '\r\n' < "${BASE_ROOT}/backup/latest")
  fi
  if [ ! -d "${BACKUP_PATH}/certificate" ]; then
    echo "[ERR] backup path: ${BACKUP_PATH}/certificate not found."
    return 1
  fi
  echo "${BACKUP_PATH}/certificate -> ${CRT_BASE_PATH}"
  # 使用 /. 语义避免空目录通配符不展开失败，且保留隐藏文件与权限/属主
  cp -a "${BACKUP_PATH}/certificate/." "${CRT_BASE_PATH}/"
  if [ $? -ne 0 ]; then
    echo "[ERR] restore ${CRT_BASE_PATH} failed"
    return 1
  fi
  if [ -d "${BACKUP_PATH}/package_cert" ] && [ -d "${PKG_CRT_BASE_PATH}" ]; then
    echo "${BACKUP_PATH}/package_cert -> ${PKG_CRT_BASE_PATH}"
    cp -a "${BACKUP_PATH}/package_cert/." "${PKG_CRT_BASE_PATH}/"
    if [ $? -ne 0 ]; then
      echo "[ERR] restore ${PKG_CRT_BASE_PATH} failed"
      return 1
    fi
  fi
  # 还原后校验主证书与备份一致
  local default_file="${CRT_BASE_PATH}/_archive/DEFAULT"
  if [ -s "${default_file}" ]; then
    local rev_name
    rev_name=$(tr -d '\r\n[:space:]' < "${default_file}")
    local bak_cert="${BACKUP_PATH}/certificate/_archive/${rev_name}/cert.pem"
    local cur_cert="${CRT_BASE_PATH}/_archive/${rev_name}/cert.pem"
    if [ -f "${bak_cert}" ] && ! cmp -s "${bak_cert}" "${cur_cert}"; then
      echo "[ERR] restored ${cur_cert} does not match backup ${bak_cert}"
      return 1
    fi
  fi
  reloadWebService
  if [ $? -ne 0 ]; then
    echo '[ERR] reloadWebService failed after revert'
    return 1
  fi
  echo 'done revertCrt'
  return 0
}

copyCrt2Plex () {
  if [ -z "${PLEX_CERTIFICATE_DIR}" ] || [ "${PLEX_CERTIFICATE_DIR}" = "xxxxxxxxxx" ]; then
    echo '[WRN] PLEX_CERTIFICATE_DIR not configured, skip Plex cert export'
    return 0
  fi
  if [ ! -d "${PLEX_CERTIFICATE_DIR}" ]; then
    echo "[WRN] PLEX_CERTIFICATE_DIR not found (${PLEX_CERTIFICATE_DIR}), skip Plex cert export"
    return 0
  fi
  if [ -z "${DOMAIN}" ]; then
    echo '[ERR] DOMAIN is empty, cannot export Plex p12'
    return 1
  fi
  if [ -z "${EXPORT_PKCS12_SECRET}" ]; then
    echo '[ERR] EXPORT_PKCS12_SECRET is empty, cannot export Plex p12'
    return 1
  fi

  echo 'export certificate to plex docker volume'
  local tmp_p12="${PLEX_CERTIFICATE_DIR}/.${DOMAIN}.p12.tmp.$$"
  local dst_p12="${PLEX_CERTIFICATE_DIR}/${DOMAIN}.p12"
  export EXPORT_PKCS12_SECRET

  # fullchain.pem = 叶子证书 + 中间 CA；使用 AES-256-CBC + SHA256 兼容 OpenSSL 1.1.1 及新版 Plex(OpenSSL 3.x)
  openssl pkcs12 -passout env:EXPORT_PKCS12_SECRET -export \
    -certpbe AES-256-CBC -keypbe AES-256-CBC -macalg SHA256 \
    -out "${tmp_p12}" \
    -inkey "${CRT_PATH}/privkey.pem" \
    -in "${CRT_PATH}/fullchain.pem"
  if [ $? -ne 0 ] || [ ! -s "${tmp_p12}" ]; then
    rm -f "${tmp_p12}"
    echo '[ERR] openssl pkcs12 export failed; existing Plex p12 was kept untouched'
    return 1
  fi
  mv -f "${tmp_p12}" "${dst_p12}"
  if [ $? -ne 0 ]; then
    rm -f "${tmp_p12}"
    echo "[ERR] failed to move ${tmp_p12} to ${dst_p12}"
    return 1
  fi

  local docker_bin="/usr/local/bin/docker"
  if [ ! -x "${docker_bin}" ]; then
    docker_bin=$(command -v docker 2>/dev/null)
  fi
  if [ -z "${docker_bin}" ]; then
    echo '[ERR] docker command not found, Plex p12 updated but container was not restarted'
    return 1
  fi
  "${docker_bin}" restart plex
  if [ $? -ne 0 ]; then
    echo '[ERR] docker restart plex failed'
    return 1
  fi
  return 0
}

# 在分发之前校验 _archive 中的证书文件，失败时调用方必须中止
verifyCrt () {
  echo 'begin verifyCrt'
  for f in cert.pem privkey.pem fullchain.pem; do
    if [ ! -s "${CRT_PATH}/${f}" ]; then
      echo "[ERR] ${CRT_PATH}/${f} missing or empty"
      return 1
    fi
  done
  openssl x509 -in "${CRT_PATH}/cert.pem" -noout -subject -issuer -dates
  local cert_text
  cert_text=$(openssl x509 -in "${CRT_PATH}/cert.pem" -noout -text 2>/dev/null)
  echo "${cert_text}" | grep -E 'Public Key Algorithm|Public-Key:|ASN1 OID|NIST CURVE'

  # 断言证书实际公钥算法与曲线/位数匹配 KEY_LENGTH，防止静默签出错误类型
  case "${KEY_LENGTH}" in
    ec-384)
      if ! echo "${cert_text}" | grep -q 'id-ecPublicKey' || ! echo "${cert_text}" | grep -qE 'secp384r1|P-384'; then
        echo "[ERR] cert.pem key type does not match expected KEY_LENGTH=${KEY_LENGTH}"
        return 1
      fi
      ;;
    ec-256)
      if ! echo "${cert_text}" | grep -q 'id-ecPublicKey' || ! echo "${cert_text}" | grep -qE 'prime256v1|P-256'; then
        echo "[ERR] cert.pem key type does not match expected KEY_LENGTH=${KEY_LENGTH}"
        return 1
      fi
      ;;
    2048|3072|4096)
      if ! echo "${cert_text}" | grep -q 'rsaEncryption' || ! echo "${cert_text}" | grep -q "(${KEY_LENGTH} bit)"; then
        echo "[ERR] cert.pem key type does not match expected KEY_LENGTH=${KEY_LENGTH}"
        return 1
      fi
      ;;
  esac

  # 域名匹配校验（OpenSSL 1.1.1+ 的 -checkhost 即使不匹配也返回 0，需检查输出文本）
  if [ -n "${DOMAIN}" ] && [ "${DOMAIN}" != "your_domain" ]; then
    local host_check
    host_check=$(openssl x509 -in "${CRT_PATH}/cert.pem" -noout -checkhost "${DOMAIN}" 2>/dev/null)
    if echo "${host_check}" | grep -q 'match certificate'; then
      if ! echo "${host_check}" | grep -q 'does match certificate'; then
        echo "[ERR] cert.pem does not match DOMAIN=${DOMAIN}: ${host_check}"
        return 1
      fi
    fi
  fi

  # 证书、私钥、fullchain 首张证书三者的公钥必须一致；切换密钥类型后最容易在这里错位
  CERT_PUB=$(openssl x509 -in "${CRT_PATH}/cert.pem" -noout -pubkey 2>/dev/null)
  KEY_PUB=$(openssl pkey -in "${CRT_PATH}/privkey.pem" -pubout 2>/dev/null)
  CHAIN_PUB=$(openssl x509 -in "${CRT_PATH}/fullchain.pem" -noout -pubkey 2>/dev/null)
  if [ -z "${CERT_PUB}" ] || [ "${CERT_PUB}" != "${KEY_PUB}" ]; then
    echo '[ERR] cert.pem does not match privkey.pem'
    return 1
  fi
  if [ "${CERT_PUB}" != "${CHAIN_PUB}" ]; then
    echo '[ERR] leaf cert in fullchain.pem does not match cert.pem'
    return 1
  fi
  openssl x509 -in "${CRT_PATH}/cert.pem" -noout -checkend 0 >/dev/null
  if [ $? -ne 0 ]; then
    echo '[ERR] cert.pem is already expired'
    return 1
  fi
  # 剩余有效期不足 30 天时输出警告，方便月度计划任务及时排查
  if ! openssl x509 -in "${CRT_PATH}/cert.pem" -noout -checkend 2592000 >/dev/null; then
    echo '[WRN] cert.pem will expire within 30 days'
  fi
  echo 'done verifyCrt'
  return 0
}

# 分发 + 重载，update 与 deploy 共用
deployCrt () {
  # 分发失败必须中止：否则 nginx 会继续读旧证书，而日志看起来像成功
  updateService
  if [ $? -ne 0 ]; then
    echo '[ERR] updateService failed, abort before reload'
    echo "[ERR] new cert is kept in ${CRT_PATH}"
    echo "[ERR] fix the problem, then run '$0 deploy' to deploy it WITHOUT re-issuing"
    echo "[ERR] (re-running '$0 update' would issue another cert and count against rate limits)"
    return 1
  fi
  reloadWebService
  if [ $? -ne 0 ]; then
    echo '[ERR] reloadWebService failed'
    return 1
  fi
  copyCrt2Plex
  if [ $? -ne 0 ]; then
    echo '[ERR] copyCrt2Plex failed'
    return 1
  fi
  return 0
}

updateCrt () {
  echo '------ begin updateCrt ------'
  initCertPath || return 1
  loadConfig update || return 1
  backupCrt update
  if [ $? -ne 0 ]; then
    echo '[ERR] backupCrt failed, abort'
    return 1
  fi
  installAcme
  if [ $? -ne 0 ]; then
    echo '[ERR] installAcme failed, abort'
    return 1
  fi
  generateCrt
  if [ $? -ne 0 ]; then
    echo '[ERR] generateCrt failed, abort'
    return 1
  fi
  verifyCrt
  if [ $? -ne 0 ]; then
    # 新证书本身有问题，恢复到签发前的状态，服务目录尚未被改动
    echo '[ERR] verifyCrt failed, begin revert'
    revertCrt
    return 1
  fi
  deployCrt
  if [ $? -ne 0 ]; then
    return 1
  fi
  echo '------ end updateCrt ------'
  return 0
}

# 只把 _archive 里已有的证书分发到各服务，不签发新证书
deployOnly () {
  echo '------ begin deployOnly ------'
  initCertPath || return 1
  loadConfig deploy || return 1
  backupCrt deploy
  if [ $? -ne 0 ]; then
    echo '[ERR] backupCrt failed, abort'
    return 1
  fi
  verifyCrt
  if [ $? -ne 0 ]; then
    echo '[ERR] verifyCrt failed, nothing was deployed'
    return 1
  fi
  deployCrt
  if [ $? -ne 0 ]; then
    return 1
  fi
  echo '------ end deployOnly ------'
  return 0
}

case "${1:-}" in
  update)
    echo "begin update cert"
    updateCrt
    # 把失败状态传出去，DSM 任务计划才能记录为失败而不是成功
    exit $?
    ;;

  deploy)
    echo "begin deploy cert (no issue)"
    deployOnly
    exit $?
    ;;

  revert)
    echo "begin revert"
    revertCrt "${2:-}"
    exit $?
    ;;

  *)
    echo "Usage: $0 {update|deploy|revert}"
    exit 1
    ;;
esac
