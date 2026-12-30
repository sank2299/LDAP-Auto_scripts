mkdir -p /usr/local/sbin /var/log
rm -f /usr/local/sbin/cluster_ldap_admin.sh

cat << '__CLUSTER_LDAP_SCRIPT__' > /usr/local/sbin/cluster_ldap_admin.sh
#!/usr/bin/env bash
# ==============================================================================
# Cluster LDAP Administration Console (389 Directory Server + SSSD + LDAP Sudo)
# Target OS   : RHEL / AlmaLinux / Rocky Linux 9+
# Target Host : login-node (Central LDAP & Shared NFS /home Master)
# Schema Mode : Full rfc2307bis + rfc2307 dual compatibility (member + memberUid)
# ==============================================================================

set -u
umask 0077

# ==============================================================================
# CONFIGURABLE VARIABLES
# ==============================================================================
LDAP_INSTANCE="login_vidya"
BASE_DN="dc=cluster,dc=local"
PEOPLE_OU="ou=people,${BASE_DN}"
GROUPS_OU="ou=groups,${BASE_DN}"
SUDOERS_OU="ou=sudoers,${BASE_DN}"
LDAP_FQDN="login-node"
LDAP_SERVER_IP="192.168.40.1"
LDAPI_URI="ldapi://%2frun%2fslapd-${LDAP_INSTANCE}.socket"
LDAPS_URI="ldaps://${LDAP_FQDN}:636"

SUDO_GROUP="slurm-admin"
SUDO_GID="10050"
MIN_ID=10000
MAX_ID=60000
SHARED_HOME_BASE="/home"

# Cluster nodes for SSSD sync & sudoers client configuration
CLUSTER_NODES=("master01" "gpu01" "cn01" "cn02" "cn03")

# Audit log configuration (secrets/passwords are NEVER written to logs)
LOG_FILE="/var/log/cluster_ldap_admin.log"
MAX_LOG_BYTES=5242880  # 5 MB auto-rotation threshold

# ==============================================================================
# TERMINAL STYLING & VISUAL BANNERS
# ==============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# ==============================================================================
# AUDIT LOGGING ENGINE (EXCLUDES SECRETS, AUTO-ROTATES AT 5MB)
# ==============================================================================
init_logging() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  touch "$LOG_FILE" 2>/dev/null || true
  chmod 0600 "$LOG_FILE" 2>/dev/null || true

  local current_size=0
  if [[ -f "$LOG_FILE" ]]; then
    current_size=$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
    if (( current_size > MAX_LOG_BYTES )); then
      mv "$LOG_FILE" "${LOG_FILE}.$(date '+%Y%m%d_%H%M%S').bak"
      touch "$LOG_FILE"
      chmod 0600 "$LOG_FILE"
      log_action "INFO" "Rotated audit log exceeding ${MAX_LOG_BYTES} bytes"
    fi
  fi
}

log_action() {
  local level="$1"
  local message="$2"
  local timestamp operator source_ip

  timestamp=$(date '+%Y-%m-%d %H:%M:%S')
  operator="${SUDO_USER:-$(whoami)}"
  source_ip=$(echo "${SSH_CLIENT:-local}" | awk '{print $1}')

  printf "[%s] [%-5s] [op=%s@%s] [inst=%s] %s\n" \
    "$timestamp" "$level" "$operator" "$source_ip" "$LDAP_INSTANCE" "$message" >> "$LOG_FILE"
}

on_exit_cleanup() {
  local exit_code=$?
  log_action "INFO" "Session ended (exit_code=${exit_code})"
}
trap on_exit_cleanup EXIT

print_splash_logo() {
  clear
  echo -e "${CYAN}${BOLD}"
  cat << 'ART'
   __     ___ ____  __   __ _       _   _ ____   ____ 
   \ \   / / |  _ \ \ \ / // \     | | | |  _ \ / ___|
    \ \ / /| | | | | \ V // _ \    | |_| | |_) | |    
     \ V / | | |_| |  | |/ ___ \   |  _  |  __/| |___ 
      \_/  |_|____/   |_/_/   \_\  |_| |_|_|    \____|
                                                      
       CENTRAL 389-DS (LDAP) & CLUSTER ACCESS CONSOLE
ART
  echo -e "${NC}${BLUE}  +------------------------------------------------------------------------+${NC}"
  echo -e "${BLUE}  |${NC} ${WHITE}Master Host :${NC} $(hostname -s) (${LDAP_SERVER_IP})   ${WHITE}Instance :${NC} ${CYAN}${LDAP_INSTANCE}${NC}           ${BLUE}|${NC}"
  echo -e "${BLUE}  |${NC} ${WHITE}Base Suffix :${NC} ${BASE_DN}      ${WHITE}Sudo Grp :${NC} ${MAGENTA}${SUDO_GROUP} (${SUDO_GID})${NC}   ${BLUE}|${NC}"
  echo -e "${BLUE}  |${NC} ${WHITE}Audit Log   :${NC} ${DIM}${LOG_FILE}${NC}                          ${BLUE}|${NC}"
  echo -e "${BLUE}  +------------------------------------------------------------------------+${NC}\n"
}

print_banner() {
  clear
  echo -e "${CYAN}${BOLD}+============================================================================+${NC}"
  echo -e "${CYAN}${BOLD}|              VIDYA HPC CLUSTER - LDAP DIRECTORY & ACCESS MANAGER           |${NC}"
  echo -e "${CYAN}${BOLD}+============================================================================+${NC}"
  echo -e "  Instance: ${BOLD}${LDAP_INSTANCE}${NC} | Suffix: ${BOLD}${BASE_DN}${NC} | Sudo Group: ${BOLD}${SUDO_GROUP} (${SUDO_GID})${NC}"
  echo -e "  Schema  : ${BOLD}rfc2307bis + rfc2307${NC} | Audit Log: ${DIM}${LOG_FILE}${NC}"
  echo -e "${CYAN}------------------------------------------------------------------------------${NC}"
}

pause_prompt() {
  echo ""
  read -rp "$(echo -e "${DIM}Press [Enter] to return...${NC}")" _
}

confirm_action() {
  local prompt_msg="$1"
  local reply=""
  echo ""
  read -rp "$(echo -e "${YELLOW}${BOLD}[CONFIRM]${NC} ${prompt_msg} (yes/no): ")" reply
  [[ "$reply" == "yes" ]]
}

# ==============================================================================
# PRE-FLIGHT, VALIDATION & COLLISION-PROOF ID ALLOCATION HELPERS
# ==============================================================================
require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[ERROR] This script must be run as root (required for LDAPI & NFS /home).${NC}" >&2
    exit 1
  fi
}

check_dependencies() {
  local missing=()
  for cmd in dsidm dsconf dsctl dscreate ldapsearch ldapadd ldapmodify ldapdelete ldappasswd sss_cache; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo -e "${YELLOW}[WARN] Missing commands: ${missing[*]}${NC}"
    echo -e "       Install via: dnf install -y 389-ds-base openldap-clients sssd sssd-ldap"
    log_action "WARN" "Missing system dependencies: ${missing[*]}"
    sleep 2
  fi
}

is_ldap_running() {
  systemctl is-active --quiet "dirsrv@${LDAP_INSTANCE}" 2>/dev/null
}

valid_posix_name() {
  local name="$1"
  [[ "$name" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

valid_id_number() {
  local num="$1"
  [[ "$num" =~ ^[0-9]+$ ]] && (( num >= MIN_ID && num <= MAX_ID ))
}

uid_in_use() {
  local check_uid="$1"
  [[ "$check_uid" == "$SUDO_GID" ]] && return 0
  getent passwd "$check_uid" >/dev/null 2>&1 && return 0
  ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(uidNumber=${check_uid})" uid 2>/dev/null | grep -q "^uid:" && return 0
  return 1
}

gid_in_use() {
  local check_gid="$1"
  [[ "$check_gid" == "$SUDO_GID" ]] && return 0
  getent group "$check_gid" >/dev/null 2>&1 && return 0
  ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(gidNumber=${check_gid})" cn 2>/dev/null | grep -q "^cn:" && return 0
  return 1
}

get_next_free_uid() {
  local highest candidate
  highest=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(objectClass=posixAccount)" uidNumber 2>/dev/null \
    | awk '/^uidNumber:/ {print $2}' | sort -n | tail -1)

  if [[ -z "$highest" || "$highest" -lt "$MIN_ID" ]]; then
    candidate="$MIN_ID"
  else
    candidate=$((highest + 1))
  fi

  while uid_in_use "$candidate" || gid_in_use "$candidate"; do
    ((candidate++))
    if (( candidate > MAX_ID )); then
      candidate="$MIN_ID"
      while uid_in_use "$candidate" || gid_in_use "$candidate"; do
        ((candidate++))
      done
      break
    fi
  done

  echo "$candidate"
}

get_next_free_gid() {
  local exclude_id="${1:-0}"
  local highest candidate
  highest=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(objectClass=posixGroup)" gidNumber 2>/dev/null \
    | awk '/^gidNumber:/ {print $2}' | grep -v "^${SUDO_GID}$" | sort -n | tail -1)

  if [[ -z "$highest" || "$highest" -lt "$MIN_ID" ]]; then
    candidate="$MIN_ID"
  else
    candidate=$((highest + 1))
  fi

  while gid_in_use "$candidate" || uid_in_use "$candidate" || [[ "$candidate" == "$exclude_id" ]]; do
    ((candidate++))
    if (( candidate > MAX_ID )); then
      candidate="$MIN_ID"
      while gid_in_use "$candidate" || uid_in_use "$candidate" || [[ "$candidate" == "$exclude_id" ]]; do
        ((candidate++))
      done
      break
    fi
  done

  echo "$candidate"
}

# ==============================================================================
# RFC2307BIS + RFC2307 DUAL-SCHEMA GROUP MEMBERSHIP HELPERS
# ==============================================================================
add_user_to_ldap_group_dual() {
  local grp_cn="$1"
  local username="$2"
  local grp_dn="cn=${grp_cn},${GROUPS_OU}"
  local user_dn="uid=${username},${PEOPLE_OU}"

  if ! ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$grp_dn" objectClass 2>/dev/null | grep -qi "groupOfNames"; then
    ldapmodify -H "$LDAPI_URI" -Y EXTERNAL >/dev/null 2>&1 << EOF || true
dn: ${grp_dn}
changetype: modify
add: objectClass
objectClass: groupOfNames
EOF
  fi

  if ! ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$grp_dn" memberUid 2>/dev/null | grep -q "^memberUid: ${username}$"; then
    ldapmodify -H "$LDAPI_URI" -Y EXTERNAL >/dev/null 2>&1 << EOF || true
dn: ${grp_dn}
changetype: modify
add: memberUid
memberUid: ${username}
EOF
  fi

  if ! ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$grp_dn" member 2>/dev/null | grep -q "^member: ${user_dn}$"; then
    ldapmodify -H "$LDAPI_URI" -Y EXTERNAL >/dev/null 2>&1 << EOF
dn: ${grp_dn}
changetype: modify
add: member
member: ${user_dn}
EOF
  fi
}

remove_user_from_ldap_group_dual() {
  local grp_cn="$1"
  local username="$2"
  local grp_dn="cn=${grp_cn},${GROUPS_OU}"
  local user_dn="uid=${username},${PEOPLE_OU}"

  if ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$grp_dn" memberUid 2>/dev/null | grep -q "^memberUid: ${username}$"; then
    ldapmodify -H "$LDAPI_URI" -Y EXTERNAL >/dev/null 2>&1 << EOF || true
dn: ${grp_dn}
changetype: modify
delete: memberUid
memberUid: ${username}
EOF
  fi

  if ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$grp_dn" member 2>/dev/null | grep -q "^member: ${user_dn}$"; then
    ldapmodify -H "$LDAPI_URI" -Y EXTERNAL >/dev/null 2>&1 << EOF || true
dn: ${grp_dn}
changetype: modify
delete: member
member: ${user_dn}
EOF
  fi
}

repair_group_rfc2307bis_members() {
  local grp_cn="$1"
  mapfile -t legacy_members < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "cn=${grp_cn},${GROUPS_OU}" memberUid 2>/dev/null \
    | awk '/^memberUid:/ {print $2}')
  for m in "${legacy_members[@]}"; do
    if ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "uid=${m},${PEOPLE_OU}" uid 2>/dev/null | grep -q "^uid:"; then
      add_user_to_ldap_group_dual "$grp_cn" "$m" >/dev/null 2>&1 || true
    fi
  done
}

display_existing_ids_table() {
  echo -e "${CYAN}${BOLD}[Existing LDAP Users & Assigned UIDs/GIDs]${NC}"
  printf "  ${WHITE}%-20s %-10s %-10s${NC}\n" "USERNAME (uid)" "UID" "PRIMARY GID"
  printf "  %-20s %-10s %-10s\n" "--------------------" "----------" "-----------"

  local user_rows
  user_rows=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(objectClass=posixAccount)" uid uidNumber gidNumber 2>/dev/null \
    | awk '
      /^dn:/ { if (u != "") printf "  %-20s %-10s %-10s\n", u, uid, gid; u=""; uid=""; gid="" }
      /^uid:/ { u=$2 }
      /^uidNumber:/ { uid=$2 }
      /^gidNumber:/ { gid=$2 }
      END { if (u != "") printf "  %-20s %-10s %-10s\n", u, uid, gid }
    ' | sort -k2 -n)

  if [[ -n "$user_rows" ]]; then
    echo "$user_rows"
  else
    echo -e "  ${DIM}(No LDAP users created yet)${NC}"
  fi

  echo ""
  echo -e "${CYAN}${BOLD}[Existing LDAP POSIX Groups & Assigned GIDs]${NC}"
  printf "  ${WHITE}%-20s %-10s %-30s${NC}\n" "GROUP NAME (cn)" "GID" "MEMBERS"
  printf "  %-20s %-10s %-30s\n" "--------------------" "----------" "------------------------------"

  local group_rows
  group_rows=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(objectClass=posixGroup)" cn gidNumber memberUid 2>/dev/null \
    | awk '
      /^dn:/ { if (cn != "") printf "  %-20s %-10s %-30s\n", cn, gid, (m == "" ? "-" : m); cn=""; gid=""; m="" }
      /^cn:/ { cn=$2 }
      /^gidNumber:/ { gid=$2 }
      /^memberUid:/ { m = (m == "" ? $2 : m ", " $2) }
      END { if (cn != "") printf "  %-20s %-10s %-30s\n", cn, gid, (m == "" ? "-" : m) }
    ' | sort -k2 -n)

  if [[ -n "$group_rows" ]]; then
    echo "$group_rows"
  else
    echo -e "  ${DIM}(No LDAP groups created yet)${NC}"
  fi
  echo -e "${CYAN}------------------------------------------------------------------------------${NC}"
}

set_user_password_secure() {
  local user_dn="$1"
  local username="$2"
  local pass1="" pass2="" tmp_pw_file

  while true; do
    echo ""
    read -rsp "Enter password for '${username}' (min 8 chars): " pass1
    echo ""
    read -rsp "Re-confirm password for '${username}': " pass2
    echo ""

    if [[ -z "$pass1" ]]; then
      echo -e "${RED}[ERROR] Password cannot be empty.${NC}"
    elif [[ ${#pass1} -lt 8 ]]; then
      echo -e "${RED}[ERROR] Password must be at least 8 characters long.${NC}"
    elif [[ "$pass1" != "$pass2" ]]; then
      echo -e "${RED}[ERROR] Passwords do not match. Please try again.${NC}"
    else
      break
    fi
  done

  tmp_pw_file=$(mktemp /run/ldap_pw.XXXXXX)
  chmod 0600 "$tmp_pw_file"
  printf "%s" "$pass1" > "$tmp_pw_file"
  unset pass1 pass2

  if ldappasswd -H "$LDAPI_URI" -Y EXTERNAL -T "$tmp_pw_file" "$user_dn" >/dev/null 2>&1; then
    shred -u "$tmp_pw_file" 2>/dev/null || rm -f "$tmp_pw_file"
    echo -e "${GREEN}[OK] Password set securely in LDAP for '${username}'.${NC}"
    log_action "AUDIT" "Password set/updated for user '${username}' (secret excluded)"
    return 0
  else
    shred -u "$tmp_pw_file" 2>/dev/null || rm -f "$tmp_pw_file"
    echo -e "${RED}[ERROR] Failed to set LDAP password for '${username}'.${NC}" >&2
    log_action "ERROR" "Failed password update for '${username}'"
    return 1
  fi
}

configure_node_sssd_sudo() {
  local target_node="$1"
  local cmd_block="
    if [[ -f /etc/sssd/sssd.conf ]]; then
      sed -i 's/^services = .*/services = nss, pam, sudo/' /etc/sssd/sssd.conf
      grep -q '^sudo_provider' /etc/sssd/sssd.conf || sed -i '/^auth_provider = ldap/a sudo_provider = ldap' /etc/sssd/sssd.conf
      grep -q '^ldap_sudo_search_base' /etc/sssd/sssd.conf || sed -i '/^ldap_group_search_base/a ldap_sudo_search_base = ${SUDOERS_OU}' /etc/sssd/sssd.conf
      chmod 0600 /etc/sssd/sssd.conf
    fi
    grep -q '^sudoers:' /etc/authselect/user-nsswitch.conf 2>/dev/null || echo 'sudoers:    files sss' >> /etc/authselect/user-nsswitch.conf
    authselect apply-changes >/dev/null 2>&1 || (grep -q '^sudoers:' /etc/nsswitch.conf || echo 'sudoers:    files sss' >> /etc/nsswitch.conf)
    sss_cache -E 2>/dev/null || true
    systemctl restart sssd 2>/dev/null || true
  "

  if [[ "$target_node" == "login-node" || "$target_node" == "$(hostname -s)" ]]; then
    bash -c "$cmd_block"
  else
    ssh -o BatchMode=yes -o ConnectTimeout=3 "$target_node" "$cmd_block" >/dev/null 2>&1
  fi
}

sync_sssd_across_cluster() {
  echo -e "\n${YELLOW}[SYNC] Refreshing SSSD cache on login-node and cluster nodes...${NC}"
  sss_cache -E 2>/dev/null || true
  local synced_nodes=() failed_nodes=()

  for node in "${CLUSTER_NODES[@]}"; do
    if ping -c 1 -W 1 "$node" >/dev/null 2>&1; then
      if ssh -o BatchMode=yes -o ConnectTimeout=3 "$node" "sss_cache -E" >/dev/null 2>&1; then
        echo -e "  ${GREEN}✔${NC} ${node}: SSSD cache refreshed"
        synced_nodes+=("$node")
      else
        echo -e "  ${YELLOW}!${NC} ${node}: Reachable, but SSH SSSD refresh skipped"
        failed_nodes+=("${node}(ssh-skip)")
      fi
    else
      echo -e "  ${RED}✘${NC} ${node}: Offline / unreachable"
      failed_nodes+=("${node}(offline)")
    fi
  done

  log_action "INFO" "SSSD cluster sync | synced=[${synced_nodes[*]:-none}] skipped=[${failed_nodes[*]:-none}]"
}

ensure_ldap_sudo_policy() {
  if ! dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup get "$SUDO_GROUP" >/dev/null 2>&1; then
    dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup create --cn "$SUDO_GROUP" --gidNumber "$SUDO_GID" >/dev/null
    echo -e "${GREEN}[OK] Created POSIX sudo group '${SUDO_GROUP}' (GID ${SUDO_GID}).${NC}"
    log_action "AUDIT" "Created POSIX sudo group '${SUDO_GROUP}' (GID ${SUDO_GID})"
  fi

  repair_group_rfc2307bis_members "$SUDO_GROUP"

  if ! ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$SUDOERS_OU" "(cn=${SUDO_GROUP})" 2>/dev/null | grep -q "^dn:"; then
    ldapadd -H "$LDAPI_URI" -Y EXTERNAL >/dev/null << EOF
dn: ${SUDOERS_OU}
objectClass: top
objectClass: organizationalUnit
ou: sudoers

dn: cn=${SUDO_GROUP},${SUDOERS_OU}
objectClass: top
objectClass: sudoRole
cn: ${SUDO_GROUP}
sudoUser: %${SUDO_GROUP}
sudoHost: ALL
sudoCommand: ALL
EOF
    echo -e "${GREEN}[OK] Created centralized LDAP sudoRole rule in ${SUDOERS_OU}.${NC}"
    log_action "AUDIT" "Created centralized sudoRole rule in ${SUDOERS_OU} for %${SUDO_GROUP}"
  fi
}

# ==============================================================================
# INITIAL SETUP / NEW LDAP BOOTSTRAP WIZARD
# ==============================================================================
initialize_new_ldap() {
  print_banner
  echo -e "${BOLD}INITIALIZE NEW 389 DIRECTORY SERVER & CLUSTER LDAP SETUP${NC}\n"

  if is_ldap_running; then
    echo -e "${RED}${BOLD}[WARNING] Instance '${LDAP_INSTANCE}' is currently ACTIVE!${NC}"
    echo "Proceeding with a new setup will permanently DESTROY all existing LDAP users, groups, and OUs."
    if ! confirm_action "Are you sure you want to WIPE and recreate '${LDAP_INSTANCE}'?"; then
      echo -e "${CYAN}Operation cancelled. Existing LDAP instance preserved.${NC}"
      log_action "WARN" "Aborted destructive LDAP re-initialization"
      pause_prompt
      return
    fi
    dsctl "$LDAP_INSTANCE" remove --do-it
    log_action "WARN" "Removed existing 389 DS instance '${LDAP_INSTANCE}' prior to rebuild"
  else
    if ! confirm_action "Initialize a new 389 DS instance '${LDAP_INSTANCE}' (${BASE_DN})?"; then
      echo -e "${CYAN}Setup cancelled.${NC}"
      pause_prompt
      return
    fi
  fi

  local dm_pass1="" dm_pass2=""
  while true; do
    echo ""
    read -rsp "Set 'cn=Directory Manager' root password (min 8 chars): " dm_pass1
    echo ""
    read -rsp "Re-confirm 'cn=Directory Manager' root password: " dm_pass2
    echo ""
    if [[ ${#dm_pass1} -ge 8 && "$dm_pass1" == "$dm_pass2" ]]; then
      break
    fi
    echo -e "${RED}[ERROR] Password must be >= 8 characters and match confirmation.${NC}"
  done

  local inf_file
  inf_file=$(mktemp /run/ds_setup.XXXXXX.inf)
  chmod 0600 "$inf_file"

  cat << EOF > "$inf_file"
[general]
config_version = 2
full_machine_name = ${LDAP_FQDN}
strict_host_checking = False

[slapd]
instance_name = ${LDAP_INSTANCE}
root_dn = cn=Directory Manager
root_password = ${dm_pass1}
port = 389
secure_port = 636
self_sign_cert = True

[backend-userroot]
sample_entries = yes
suffix = ${BASE_DN}
EOF
  unset dm_pass1 dm_pass2

  echo -e "\n${YELLOW}[1/3] Creating 389 Directory Server instance '${LDAP_INSTANCE}'...${NC}"
  if dscreate from-file "$inf_file"; then
    shred -u "$inf_file" 2>/dev/null || rm -f "$inf_file"
    systemctl enable --now "dirsrv@${LDAP_INSTANCE}"
    log_action "AUDIT" "Initialized and started 389 DS instance '${LDAP_INSTANCE}' (${BASE_DN})"
  else
    shred -u "$inf_file" 2>/dev/null || rm -f "$inf_file"
    echo -e "${RED}[ERROR] Failed to create 389 DS instance.${NC}" >&2
    log_action "ERROR" "dscreate failed for instance '${LDAP_INSTANCE}'"
    pause_prompt
    return
  fi

  echo -e "${YELLOW}[2/3] Configuring centralized LDAP sudoers (${SUDO_GROUP})...${NC}"
  ensure_ldap_sudo_policy

  echo -e "${YELLOW}[3/3] Configuring SSSD sudo & nsswitch across login-node and compute nodes...${NC}"
  configure_node_sssd_sudo "login-node"
  for node in "${CLUSTER_NODES[@]}"; do
    if ping -c 1 -W 1 "$node" >/dev/null 2>&1; then
      configure_node_sssd_sudo "$node" && echo -e "  ${GREEN}✔${NC} ${node}: SSSD + sudoers configured"
    fi
  done

  echo -e "\n${GREEN}${BOLD}[SUCCESS] New LDAP directory '${LDAP_INSTANCE}' is initialized and ready.${NC}"
  pause_prompt
}

# ==============================================================================
# MENU OPTION 1: DISPLAY CURRENT LDAP CONFIGURATION & CONNECTION STATUS
# ==============================================================================
option_1_show_config() {
  print_banner
  echo -e "${BOLD}1. CURRENT LDAP CONFIGURATION & CONNECTION STATUS${NC}\n"
  log_action "INFO" "Viewed LDAP configuration and connection status"

  echo -e "${CYAN}[1] 389 DS Service Status${NC}"
  if is_ldap_running; then
    echo -e "  Service (dirsrv@${LDAP_INSTANCE}) : ${GREEN}${BOLD}ACTIVE (Running)${NC}"
  else
    echo -e "  Service (dirsrv@${LDAP_INSTANCE}) : ${RED}${BOLD}INACTIVE / STOPPED${NC}"
  fi

  echo -e "\n${CYAN}[2] Bound Network Ports (LDAP 389 / LDAPS 636)${NC}"
  ss -tulpn | grep -E ":(389|636)\b" || echo "  No LDAP ports currently listening."

  echo -e "\n${CYAN}[3] Encrypted Connection Test (LDAPI & LDAPS)${NC}"
  if ldapwhoami -Q -H "$LDAPI_URI" -Y EXTERNAL >/dev/null 2>&1; then
    echo -e "  LDAPI Local Socket (${LDAPI_URI}) : ${GREEN}Connected (EXTERNAL SASL)${NC}"
  else
    echo -e "  LDAPI Local Socket (${LDAPI_URI}) : ${RED}Connection Failed${NC}"
  fi

  if LDAPTLS_REQCERT=allow ldapsearch -LLL -x -H "$LDAPS_URI" -b "$BASE_DN" -s base "(objectClass=*)" namingContexts >/dev/null 2>&1; then
    echo -e "  LDAPS Encrypted (${LDAPS_URI})       : ${GREEN}Connected (TLS Handshake OK)${NC}"
  else
    echo -e "  LDAPS Encrypted (${LDAPS_URI})       : ${YELLOW}Unreachable or Cert Verification Pending${NC}"
  fi

  echo -e "\n${CYAN}[4] Centralized Sudo Policy in LDAP (${SUDOERS_OU})${NC}"
  ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$SUDOERS_OU" cn sudoUser sudoHost sudoCommand 2>/dev/null \
    || echo "  ${SUDOERS_OU} not configured."

  echo -e "\n${CYAN}[5] Local NSS Sudoers & SSSD Sudo Status${NC}"
  echo "  nsswitch.conf : $(grep '^sudoers:' /etc/nsswitch.conf || echo 'MISSING sudoers line!')"
  echo "  sssd.conf     : $(grep -E '^(services|sudo_provider|ldap_sudo_search_base|ldap_schema)' /etc/sssd/sssd.conf 2>/dev/null | tr '\n' ' ')"

  pause_prompt
}

# ==============================================================================
# MENU OPTION 2: LIST EXISTING OUs, GROUPS, AND CNs
# ==============================================================================
option_2_list_ous_groups() {
  print_banner
  echo -e "${BOLD}2. ORGANIZATIONAL UNITS (OUs), GROUPS & COMMON NAMES (CNs)${NC}\n"
  log_action "INFO" "Listed organizational units and POSIX groups"

  echo -e "${CYAN}[Organizational Units]${NC}"
  ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(objectClass=organizationalUnit)" dn ou 2>/dev/null \
    || echo "  Unable to query OUs."

  echo -e "${CYAN}[POSIX Groups (CN | GID | Members)]${NC}"
  printf "  %-22s %-10s %s\n" "COMMON NAME (cn)" "GID" "MEMBERS (memberUid)"
  printf "  %-22s %-10s %s\n" "----------------" "---" "-------------------"

  ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(objectClass=posixGroup)" cn gidNumber memberUid 2>/dev/null \
    | awk '
      /^dn:/ { if (cn != "") printf "  %-22s %-10s %s\n", cn, gid, (members == "" ? "-" : members); cn=""; gid=""; members="" }
      /^cn:/ { cn=$2 }
      /^gidNumber:/ { gid=$2 }
      /^memberUid:/ { members = (members == "" ? $2 : members ", " $2) }
      END { if (cn != "") printf "  %-22s %-10s %s\n", cn, gid, (members == "" ? "-" : members) }
    ' | sort -k2 -n

  pause_prompt
}

# ==============================================================================
# MENU OPTION 3: LIST USERS & INSPECT SELECTED USER ATTRIBUTES
# ==============================================================================
option_3_inspect_user() {
  print_banner
  echo -e "${BOLD}3. SELECT USER & VIEW LDAP ATTRIBUTES / GROUP MEMBERSHIPS${NC}\n"

  mapfile -t users < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user list 2>/dev/null | sort)
  if [[ ${#users[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No LDAP users found in ${BASE_DN}.${NC}"
    pause_prompt
    return
  fi

  echo "Available LDAP Users:"
  PS3=$'\nSelect user number (or choose Return): '
  select chosen_user in "${users[@]}" "Return to Main Menu"; do
    if [[ "$chosen_user" == "Return to Main Menu" ]]; then
      return
    elif [[ -n "$chosen_user" ]]; then
      log_action "INFO" "Inspected LDAP attributes for user '${chosen_user}'"
      echo -e "\n${CYAN}--- Directory Attributes for '${chosen_user}' ---${NC}"
      dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user get "$chosen_user"

      echo -e "\n${CYAN}--- Resolved POSIX Identity & Groups (id ${chosen_user}) ---${NC}"
      id "$chosen_user" 2>/dev/null || echo "  Not yet resolved by NSS."

      echo -e "\n${CYAN}--- Secondary LDAP Group Entries ---${NC}"
      ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(&(objectClass=posixGroup)(|(memberUid=${chosen_user})(member=uid=${chosen_user},${PEOPLE_OU})))" cn gidNumber 2>/dev/null \
        | awk '/^cn:/ {c=$2} /^gidNumber:/ {print "  Group: " c " (GID " $2 ")"}'

      echo -e "\n${CYAN}--- Cluster-Wide Sudo Status ---${NC}"
      if id -nG "$chosen_user" 2>/dev/null | grep -qw "$SUDO_GROUP"; then
        echo -e "  ${GREEN}${BOLD}ENABLED${NC} (Member of '${SUDO_GROUP}')"
      else
        echo -e "  ${YELLOW}DISABLED${NC} (Not resolved in '${SUDO_GROUP}' - run Option [9] if recently added)"
      fi

      echo -e "\n${CYAN}--- Shared NFS Home Directory ---${NC}"
      ls -ld "${SHARED_HOME_BASE}/${chosen_user}" 2>/dev/null || echo "  ${SHARED_HOME_BASE}/${chosen_user} not yet created."
      break
    else
      echo -e "${RED}Invalid selection. Enter a valid number from the list.${NC}"
    fi
  done

  pause_prompt
}

# ==============================================================================
# MENU OPTION 4: GROUP & MEMBERSHIP MANAGEMENT (ADD / REMOVE GROUP OR MEMBER)
# ==============================================================================
create_group_subflow() {
  print_banner
  echo -e "${BOLD}4A. CREATE A NEW LDAP POSIX GROUP${NC}\n"

  display_existing_ids_table

  local default_gid grp_name grp_gid
  default_gid=$(get_next_free_gid)

  read -rp "Enter new group name (lowercase, e.g., gpu-users): " grp_name
  if ! valid_posix_name "$grp_name"; then
    echo -e "${RED}[ERROR] Invalid group name. Use lowercase letters, numbers, '_', or '-' (max 32 chars).${NC}"
    log_action "WARN" "Rejected invalid group name '${grp_name}'"
    pause_prompt
    return
  fi

  if getent group "$grp_name" >/dev/null 2>&1 || dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup get "$grp_name" >/dev/null 2>&1; then
    echo -e "${RED}[ERROR] Group '${grp_name}' already exists on the system or in LDAP.${NC}"
    pause_prompt
    return
  fi

  echo -e "${GREEN}[INFO] Next verified available GID: ${BOLD}${default_gid}${NC}"
  read -rp "Enter GID number (${MIN_ID}-${MAX_ID}) [Press Enter for ${default_gid}]: " grp_gid
  grp_gid="${grp_gid:-$default_gid}"

  if ! valid_id_number "$grp_gid"; then
    echo -e "${RED}[ERROR] GID must be an integer between ${MIN_ID} and ${MAX_ID}.${NC}"
    pause_prompt
    return
  fi

  if gid_in_use "$grp_gid" || uid_in_use "$grp_gid"; then
    echo -e "${RED}[ERROR] GID ${grp_gid} is already assigned to an existing group or user.${NC}"
    log_action "WARN" "Blocked duplicate GID ${grp_gid} for group '${grp_name}'"
    pause_prompt
    return
  fi

  if ! confirm_action "Create POSIX group '${grp_name}' with GID ${grp_gid}?"; then
    echo -e "${CYAN}Group creation cancelled.${NC}"
    pause_prompt
    return
  fi

  if dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup create --cn "$grp_name" --gidNumber "$grp_gid"; then
    echo -e "${GREEN}[OK] Group '${grp_name}' (GID ${grp_gid}) created.${NC}"
    log_action "AUDIT" "Created POSIX group '${grp_name}' (GID ${grp_gid})"
    sync_sssd_across_cluster
  else
    echo -e "${RED}[ERROR] Failed to create group '${grp_name}'.${NC}" >&2
    log_action "ERROR" "Failed to create POSIX group '${grp_name}'"
  fi

  pause_prompt
}

delete_group_subflow() {
  print_banner
  echo -e "${BOLD}4B. REMOVE / DELETE AN LDAP POSIX GROUP${NC}\n"

  display_existing_ids_table

  mapfile -t groups < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null | sort)
  if [[ ${#groups[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No LDAP POSIX groups found.${NC}"
    pause_prompt
    return
  fi

  echo "Select the group to delete (only this group entry will be removed; users remain untouched):"
  PS3=$'\nSelect group number (or Cancel): '
  select del_grp in "${groups[@]}" "Cancel"; do
    if [[ "$del_grp" == "Cancel" ]]; then
      return
    elif [[ -n "$del_grp" ]]; then
      if [[ "$del_grp" == "$SUDO_GROUP" ]]; then
        echo -e "${RED}[BLOCKED] '${SUDO_GROUP}' is the protected cluster sudo group and cannot be deleted here.${NC}"
        log_action "WARN" "Blocked attempt to delete protected sudo group '${SUDO_GROUP}'"
        pause_prompt
        return
      fi

      # Look up the exact DN of the selected group so ONLY this single DN is deleted
      local grp_dn
      grp_dn=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(&(objectClass=posixGroup)(cn=${del_grp}))" dn 2>/dev/null \
        | awk '/^dn: / {sub(/^dn: /, ""); print; exit}')

      if [[ -z "$grp_dn" ]]; then
        echo -e "${RED}[ERROR] Could not locate exact DN for group '${del_grp}'.${NC}"
        pause_prompt
        return
      fi

      echo -e "\n${YELLOW}[WARNING] Target DN to delete: ${BOLD}${grp_dn}${NC}"
      echo -e "${DIM}No users or other groups will be modified.${NC}"
      if ! confirm_action "Permanently delete ONLY LDAP group '${del_grp}'?"; then
        echo -e "${CYAN}Group deletion cancelled.${NC}"
        pause_prompt
        return
      fi

      if ldapdelete -H "$LDAPI_URI" -Y EXTERNAL "$grp_dn"; then
        echo -e "${GREEN}[OK] Permanently deleted LDAP group '${del_grp}' (${grp_dn}).${NC}"
        log_action "AUDIT" "Deleted LDAP POSIX group '${del_grp}' (${grp_dn})"
        sync_sssd_across_cluster
      else
        echo -e "${RED}[ERROR] ldapdelete failed for '${grp_dn}'.${NC}" >&2
        log_action "ERROR" "Failed to delete LDAP group '${del_grp}' (${grp_dn})"
      fi
      break
    else
      echo -e "${RED}Invalid selection.${NC}"
    fi
  done

  pause_prompt
}

add_user_to_group_subflow() {
  print_banner
  echo -e "${BOLD}4C. ADD AN EXISTING USER TO AN LDAP GROUP${NC}\n"

  mapfile -t users < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user list 2>/dev/null | sort)
  mapfile -t groups < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null | sort)

  if [[ ${#users[@]} -eq 0 || ${#groups[@]} -eq 0 ]]; then
    echo -e "${YELLOW}Both users and groups must exist in LDAP first.${NC}"
    pause_prompt
    return
  fi

  local sel_user="" sel_grp=""
  echo "Step 1: Select user to add:"
  PS3=$'\nEnter user number: '
  select u in "${users[@]}" "Cancel"; do
    [[ "$u" == "Cancel" ]] && return
    if [[ -n "$u" ]]; then sel_user="$u"; break; fi
  done

  echo -e "\nStep 2: Select target group for '${sel_user}':"
  PS3=$'\nEnter group number: '
  select g in "${groups[@]}" "Cancel"; do
    [[ "$g" == "Cancel" ]] && return
    if [[ -n "$g" ]]; then sel_grp="$g"; break; fi
  done

  if ! confirm_action "Add user '${sel_user}' to group '${sel_grp}'?"; then
    echo -e "${CYAN}Operation cancelled.${NC}"
    pause_prompt
    return
  fi

  if add_user_to_ldap_group_dual "$sel_grp" "$sel_user"; then
    echo -e "${GREEN}[OK] Added '${sel_user}' to '${sel_grp}' (rfc2307bis + rfc2307).${NC}"
    log_action "AUDIT" "Added user '${sel_user}' to group '${sel_grp}'"
    sync_sssd_across_cluster
  else
    echo -e "${RED}[ERROR] Failed to add '${sel_user}' to '${sel_grp}'.${NC}" >&2
    log_action "ERROR" "Failed adding user '${sel_user}' to group '${sel_grp}'"
  fi

  pause_prompt
}

remove_user_from_group_subflow() {
  print_banner
  echo -e "${BOLD}4D. REMOVE A USER FROM AN LDAP GROUP${NC}\n"

  mapfile -t groups < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null | sort)
  if [[ ${#groups[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No LDAP groups found.${NC}"
    pause_prompt
    return
  fi

  local sel_grp=""
  echo "Step 1: Select the group to remove a member from:"
  PS3=$'\nEnter group number: '
  select g in "${groups[@]}" "Cancel"; do
    [[ "$g" == "Cancel" ]] && return
    if [[ -n "$g" ]]; then sel_grp="$g"; break; fi
  done

  mapfile -t members < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "cn=${sel_grp},${GROUPS_OU}" memberUid 2>/dev/null \
    | awk '/^memberUid:/ {print $2}' | sort)

  if [[ ${#members[@]} -eq 0 ]]; then
    echo -e "${YELLOW}[INFO] Group '${sel_grp}' currently has no secondary members.${NC}"
    pause_prompt
    return
  fi

  echo -e "\nStep 2: Select the user to remove from '${sel_grp}':"
  PS3=$'\nEnter user number: '
  select m in "${members[@]}" "Cancel"; do
    [[ "$m" == "Cancel" ]] && return
    if [[ -n "$m" ]]; then
      if ! confirm_action "Remove user '${m}' from group '${sel_grp}'?"; then
        echo -e "${CYAN}Operation cancelled.${NC}"
        pause_prompt
        return
      fi

      remove_user_from_ldap_group_dual "$sel_grp" "$m"
      echo -e "${GREEN}[OK] Removed '${m}' from group '${sel_grp}'.${NC}"
      log_action "AUDIT" "Removed user '${m}' from group '${sel_grp}'"
      sync_sssd_across_cluster
      break
    fi
  done

  pause_prompt
}

option_4_group_menu() {
  while true; do
    print_banner
    echo -e "${BOLD}4. GROUP & MEMBERSHIP MANAGEMENT${NC}\n"
    echo -e "  ${BOLD}[1]${NC} Create a New LDAP Group (shows existing GIDs)"
    echo -e "  ${BOLD}[2]${NC} Remove / Delete an Existing LDAP Group"
    echo -e "  ${BOLD}[3]${NC} Add an Existing User to a Group"
    echo -e "  ${BOLD}[4]${NC} Remove a User from a Group"
    echo -e "  ${BOLD}[0]${NC} Return to Main Menu"
    echo ""
    read -rp "  Choose an option [0-4]: " g_choice

    case "$g_choice" in
      1) create_group_subflow ;;
      2) delete_group_subflow ;;
      3) add_user_to_group_subflow ;;
      4) remove_user_from_group_subflow ;;
      0) return ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
    esac
  done
}

# ==============================================================================
# MENU OPTION 5: USER MANAGEMENT (CREATE OR REMOVE LDAP USER)
# ==============================================================================
create_user_subflow() {
  print_banner
  echo -e "${BOLD}5A. CREATE A NEW CLUSTER LDAP USER${NC}\n"

  display_existing_ids_table

  local default_uid new_user new_uid full_name
  default_uid=$(get_next_free_uid)

  read -rp "Enter new username (lowercase, e.g., alice): " new_user
  if ! valid_posix_name "$new_user"; then
    echo -e "${RED}[ERROR] Invalid username. Use lowercase letters, numbers, '_', or '-' (max 32 chars).${NC}"
    log_action "WARN" "Rejected invalid username '${new_user}'"
    pause_prompt
    return
  fi

  if id "$new_user" >/dev/null 2>&1 || getent group "$new_user" >/dev/null 2>&1 || dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user get "$new_user" >/dev/null 2>&1; then
    echo -e "${RED}[ERROR] Username or primary group '${new_user}' already exists.${NC}"
    pause_prompt
    return
  fi

  echo -e "${GREEN}[INFO] Next verified available UID/GID: ${BOLD}${default_uid}${NC}"
  read -rp "Enter UID/Primary GID (${MIN_ID}-${MAX_ID}) [Press Enter for ${default_uid}]: " new_uid
  new_uid="${new_uid:-$default_uid}"

  if ! valid_id_number "$new_uid"; then
    echo -e "${RED}[ERROR] UID/GID must be an integer between ${MIN_ID} and ${MAX_ID}.${NC}"
    pause_prompt
    return
  fi

  if uid_in_use "$new_uid" || gid_in_use "$new_uid"; then
    echo -e "${RED}[ERROR] UID or GID ${new_uid} is already assigned to an existing user or group.${NC}"
    log_action "WARN" "Blocked duplicate UID/GID ${new_uid} for user '${new_user}'"
    pause_prompt
    return
  fi

  read -rp "Enter Full / Display Name [Press Enter for '${new_user}']: " full_name
  full_name="${full_name:-$new_user}"

  echo -e "\n${CYAN}Secondary Group Assignment:${NC}"
  echo "  1) Add user to an EXISTING LDAP group"
  echo "  2) Create a NEW LDAP group and add user to it"
  echo "  3) None (primary group '${new_user}' only)"
  read -rp "Choose option [1-3]: " grp_opt

  local target_group="" create_new_grp="no" new_grp_gid=""
  case "$grp_opt" in
    1)
      mapfile -t existing_groups < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null | sort)
      if [[ ${#existing_groups[@]} -eq 0 ]]; then
        echo -e "${YELLOW}No existing groups found; skipping secondary group.${NC}"
      else
        PS3=$'Select existing group number: '
        select g in "${existing_groups[@]}" "Skip"; do
          if [[ "$g" == "Skip" ]]; then
            break
          elif [[ -n "$g" ]]; then
            target_group="$g"
            break
          fi
        done
      fi
      ;;
    2)
      local sug_gid
      sug_gid=$(get_next_free_gid "$new_uid")
      read -rp "Enter new group name: " target_group
      if ! valid_posix_name "$target_group"; then
        echo -e "${RED}[ERROR] Invalid group name.${NC}"
        pause_prompt
        return
      fi
      if getent group "$target_group" >/dev/null 2>&1 || dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup get "$target_group" >/dev/null 2>&1; then
        echo -e "${RED}[ERROR] Group '${target_group}' already exists.${NC}"
        pause_prompt
        return
      fi
      echo -e "${GREEN}[INFO] Next verified available GID for '${target_group}': ${BOLD}${sug_gid}${NC}"
      read -rp "Enter GID for '${target_group}' [Press Enter for ${sug_gid}]: " new_grp_gid
      new_grp_gid="${new_grp_gid:-$sug_gid}"
      if ! valid_id_number "$new_grp_gid" || gid_in_use "$new_grp_gid" || uid_in_use "$new_grp_gid" || [[ "$new_grp_gid" == "$new_uid" ]]; then
        echo -e "${RED}[ERROR] Invalid or already assigned GID ${new_grp_gid}.${NC}"
        pause_prompt
        return
      fi
      create_new_grp="yes"
      ;;
    *)
      target_group=""
      ;;
  esac

  echo -e "\n${CYAN}--- Summary of New User ---${NC}"
  echo "  Username       : ${new_user}"
  echo "  Display Name   : ${full_name}"
  echo "  UID / GID      : ${new_uid} / ${new_uid}"
  echo "  Home Directory : ${SHARED_HOME_BASE}/${new_user}"
  echo "  Extra Group    : ${target_group:-None} $( [[ "$create_new_grp" == "yes" ]] && echo "(New GID ${new_grp_gid})" )"

  if ! confirm_action "Create user '${new_user}' with these settings?"; then
    echo -e "${CYAN}User creation cancelled.${NC}"
    pause_prompt
    return
  fi

  dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup create --cn "$new_user" --gidNumber "$new_uid" >/dev/null
  if ! dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user create \
    --uid "$new_user" \
    --cn "$new_user" \
    --displayName "$full_name" \
    --uidNumber "$new_uid" \
    --gidNumber "$new_uid" \
    --homeDirectory "${SHARED_HOME_BASE}/${new_user}"; then
    echo -e "${RED}[ERROR] Failed to create user '${new_user}' in LDAP.${NC}" >&2
    log_action "ERROR" "Failed to create LDAP user '${new_user}'"
    pause_prompt
    return
  fi
  log_action "AUDIT" "Created LDAP user '${new_user}' (UID=${new_uid}, GID=${new_uid}, home=${SHARED_HOME_BASE}/${new_user})"

  set_user_password_secure "uid=${new_user},${PEOPLE_OU}" "$new_user"

  mkhomedir_helper "$new_user" 2>/dev/null || mkdir -p "${SHARED_HOME_BASE}/${new_user}"
  chown -R "${new_uid}:${new_uid}" "${SHARED_HOME_BASE}/${new_user}"
  chmod 0700 "${SHARED_HOME_BASE}/${new_user}"
  echo -e "${GREEN}[OK] Provisioned shared home directory ${SHARED_HOME_BASE}/${new_user}.${NC}"
  log_action "INFO" "Provisioned shared NFS home directory ${SHARED_HOME_BASE}/${new_user}"

  if [[ -n "$target_group" ]]; then
    if [[ "$create_new_grp" == "yes" ]]; then
      dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup create --cn "$target_group" --gidNumber "$new_grp_gid" >/dev/null
      log_action "AUDIT" "Created POSIX group '${target_group}' (GID=${new_grp_gid})"
    fi
    add_user_to_ldap_group_dual "$target_group" "$new_user"
    echo -e "${GREEN}[OK] Added '${new_user}' to group '${target_group}'.${NC}"
    log_action "AUDIT" "Added '${new_user}' to group '${target_group}'"
  fi

  sync_sssd_across_cluster
  echo -e "\n${GREEN}${BOLD}[SUCCESS] User '${new_user}' is active across the cluster.${NC}"
  pause_prompt
}

delete_user_subflow() {
  print_banner
  echo -e "${BOLD}5B. REMOVE / DELETE AN LDAP USER (EXACT USER ONLY)${NC}\n"

  display_existing_ids_table

  mapfile -t users < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user list 2>/dev/null | sort)
  if [[ ${#users[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No LDAP users found to delete.${NC}"
    pause_prompt
    return
  fi

  echo "Select the LDAP user to remove (all other users and groups remain untouched):"
  PS3=$'\nSelect user number (or Cancel): '
  select del_user in "${users[@]}" "Cancel"; do
    if [[ "$del_user" == "Cancel" ]]; then
      return
    elif [[ -n "$del_user" ]]; then
      # Resolve exact user DN from LDAP
      local user_dn
      user_dn=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(&(objectClass=posixAccount)(uid=${del_user}))" dn 2>/dev/null \
        | awk '/^dn: / {sub(/^dn: /, ""); print; exit}')

      if [[ -z "$user_dn" ]]; then
        echo -e "${RED}[ERROR] Could not locate exact DN for user '${del_user}'.${NC}"
        pause_prompt
        return
      fi

      echo -e "\n${YELLOW}[WARNING] Target User DN to delete: ${BOLD}${user_dn}${NC}"
      echo -e "${DIM}Only '${del_user}' will be removed. All other users and shared groups remain untouched.${NC}"
      if ! confirm_action "Permanently delete ONLY LDAP user '${del_user}'?"; then
        echo -e "${CYAN}User deletion cancelled.${NC}"
        pause_prompt
        return
      fi

      # 1. Remove ONLY this user's membership references from secondary groups
      mapfile -t member_groups < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(&(objectClass=posixGroup)(|(memberUid=${del_user})(member=${user_dn})))" cn 2>/dev/null \
        | awk '/^cn:/ {print $2}')
      for g in "${member_groups[@]}"; do
        remove_user_from_ldap_group_dual "$g" "$del_user"
        echo -e "  ${GREEN}✔${NC} Removed '${del_user}' from group '${g}' (group preserved)"
        log_action "AUDIT" "Removed '${del_user}' from group '${g}' during user deletion"
      done

      # 2. Delete ONLY this user's exact DN via ldapdelete
      if ldapdelete -H "$LDAPI_URI" -Y EXTERNAL "$user_dn"; then
        echo -e "${GREEN}[OK] Permanently deleted LDAP user '${del_user}' (${user_dn}).${NC}"
        log_action "AUDIT" "Deleted LDAP user '${del_user}' (${user_dn})"
      else
        echo -e "${RED}[ERROR] ldapdelete failed for '${user_dn}'.${NC}" >&2
        log_action "ERROR" "Failed to delete LDAP user '${del_user}' (${user_dn})"
        pause_prompt
        return
      fi

      # 3. Optional cleanup of private primary group (ONLY if named identically to del_user and empty)
      local priv_grp_dn
      priv_grp_dn=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" "(&(objectClass=posixGroup)(cn=${del_user}))" dn 2>/dev/null \
        | awk '/^dn: / {sub(/^dn: /, ""); print; exit}')
      if [[ -n "$priv_grp_dn" && "$del_user" != "$SUDO_GROUP" ]]; then
        local other_members
        other_members=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$priv_grp_dn" memberUid member 2>/dev/null | grep -E "^(memberUid|member):" | wc -l)
        if [[ "$other_members" -eq 0 ]]; then
          if confirm_action "Also remove '${del_user}'s empty private primary group (${priv_grp_dn})?"; then
            ldapdelete -H "$LDAPI_URI" -Y EXTERNAL "$priv_grp_dn" && \
              echo -e "${GREEN}[OK] Deleted empty private group '${del_user}'.${NC}"
            log_action "AUDIT" "Deleted empty private group '${del_user}' (${priv_grp_dn})"
          else
            echo -e "${CYAN}Kept group '${del_user}' untouched.${NC}"
          fi
        fi
      fi

      # 4. Optional cleanup of shared NFS /home/<user>
      if [[ -d "${SHARED_HOME_BASE}/${del_user}" ]]; then
        echo ""
        echo "Shared home directory ${SHARED_HOME_BASE}/${del_user} exists:"
        echo "  1) Keep ${SHARED_HOME_BASE}/${del_user} intact (Recommended)"
        echo "  2) Archive to ${SHARED_HOME_BASE}/${del_user}_deleted_$(date +%Y%m%d).tar.gz and remove folder"
        echo "  3) Permanently delete ${SHARED_HOME_BASE}/${del_user}"
        read -rp "Choose home directory action [1-3]: " home_act
        case "$home_act" in
          2)
            local archive_path="${SHARED_HOME_BASE}/${del_user}_deleted_$(date +%Y%m%d_%H%M%S).tar.gz"
            tar -czf "$archive_path" -C "${SHARED_HOME_BASE}" "${del_user}" && \
              rm -rf "${SHARED_HOME_BASE}/${del_user}"
            echo -e "${GREEN}[OK] Archived to ${archive_path} and removed folder.${NC}"
            log_action "AUDIT" "Archived ${SHARED_HOME_BASE}/${del_user} to ${archive_path}"
            ;;
          3)
            if confirm_action "PERMANENTLY delete all files in ${SHARED_HOME_BASE}/${del_user}?"; then
              rm -rf "${SHARED_HOME_BASE}/${del_user}"
              echo -e "${GREEN}[OK] Deleted ${SHARED_HOME_BASE}/${del_user}.${NC}"
              log_action "WARN" "Permanently deleted directory ${SHARED_HOME_BASE}/${del_user}"
            fi
            ;;
          *)
            echo -e "${CYAN}Kept ${SHARED_HOME_BASE}/${del_user}.${NC}"
            log_action "INFO" "Retained directory ${SHARED_HOME_BASE}/${del_user}"
            ;;
        esac
      fi

      sync_sssd_across_cluster
      break
    else
      echo -e "${RED}Invalid selection.${NC}"
    fi
  done

  pause_prompt
}

option_5_user_menu() {
  while true; do
    print_banner
    echo -e "${BOLD}5. USER MANAGEMENT (CREATE OR REMOVE LDAP USER)${NC}\n"
    echo -e "  ${BOLD}[1]${NC} Create a New LDAP User (shows existing UIDs/GIDs, password & group)"
    echo -e "  ${BOLD}[2]${NC} Remove / Delete an Existing LDAP User (Exact User Only)"
    echo -e "  ${BOLD}[0]${NC} Return to Main Menu"
    echo ""
    read -rp "  Choose an option [0-2]: " u_choice

    case "$u_choice" in
      1) create_user_subflow ;;
      2) delete_user_subflow ;;
      0) return ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
    esac
  done
}

# ==============================================================================
# MENU OPTION 6: CLUSTER-WIDE SUDO ACCESS (ADD OR REMOVE FROM SUDO GROUP)
# ==============================================================================
grant_sudo_subflow() {
  print_banner
  echo -e "${BOLD}6A. GRANT CLUSTER-WIDE SUDO ACCESS (ADD TO '${SUDO_GROUP}')${NC}\n"

  ensure_ldap_sudo_policy

  mapfile -t all_users < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user list 2>/dev/null | sort)
  local eligible_users=()
  for u in "${all_users[@]}"; do
    if ! (ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "cn=${SUDO_GROUP},${GROUPS_OU}" member 2>/dev/null | grep -q "^member: uid=${u},${PEOPLE_OU}$"); then
      eligible_users+=("$u")
    fi
  done

  if [[ ${#eligible_users[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No non-admin LDAP users available to add (all existing users are already configured in '${SUDO_GROUP}').${NC}"
    pause_prompt
    return
  fi

  echo "Select a user to GRANT cluster-wide sudo privileges:"
  PS3=$'\nSelect user number (or Cancel): '
  select sudo_candidate in "${eligible_users[@]}" "Cancel"; do
    if [[ "$sudo_candidate" == "Cancel" ]]; then
      return
    elif [[ -n "$sudo_candidate" ]]; then
      if ! confirm_action "Grant full cluster-wide sudo privileges to '${sudo_candidate}' via '${SUDO_GROUP}'?"; then
        echo -e "${CYAN}Sudo assignment cancelled.${NC}"
        pause_prompt
        return
      fi

      if add_user_to_ldap_group_dual "$SUDO_GROUP" "$sudo_candidate"; then
        echo -e "${GREEN}[OK] Added '${sudo_candidate}' to '${SUDO_GROUP}' (rfc2307bis + rfc2307).${NC}"
        log_action "AUDIT" "GRANTED cluster-wide sudo privileges to '${sudo_candidate}' via '${SUDO_GROUP}'"
        sync_sssd_across_cluster
        echo -e "\n${GREEN}${BOLD}[SUCCESS] '${sudo_candidate}' now has sudo privileges across all cluster nodes.${NC}"
      else
        echo -e "${RED}[ERROR] Failed to add '${sudo_candidate}' to '${SUDO_GROUP}'.${NC}" >&2
        log_action "ERROR" "Failed to grant sudo privileges to '${sudo_candidate}'"
      fi
      break
    else
      echo -e "${RED}Invalid selection.${NC}"
    fi
  done

  pause_prompt
}

revoke_sudo_subflow() {
  print_banner
  echo -e "${BOLD}6B. REVOKE CLUSTER-WIDE SUDO ACCESS (REMOVE FROM '${SUDO_GROUP}')${NC}\n"

  ensure_ldap_sudo_policy

  mapfile -t sudo_members < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "cn=${SUDO_GROUP},${GROUPS_OU}" memberUid 2>/dev/null \
    | awk '/^memberUid:/ {print $2}' | sort)

  if [[ ${#sudo_members[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No users are currently listed as members of '${SUDO_GROUP}'.${NC}"
    pause_prompt
    return
  fi

  echo "Current Sudo Administrators in '${SUDO_GROUP}':"
  PS3=$'\nSelect user number to REVOKE sudo access (or Cancel): '
  select revoke_user in "${sudo_members[@]}" "Cancel"; do
    if [[ "$revoke_user" == "Cancel" ]]; then
      return
    elif [[ -n "$revoke_user" ]]; then
      if ! confirm_action "Revoke cluster-wide sudo privileges from '${revoke_user}'?"; then
        echo -e "${CYAN}Operation cancelled.${NC}"
        pause_prompt
        return
      fi

      remove_user_from_ldap_group_dual "$SUDO_GROUP" "$revoke_user"
      echo -e "${GREEN}[OK] Removed '${revoke_user}' from '${SUDO_GROUP}'.${NC}"
      log_action "AUDIT" "REVOKED cluster-wide sudo privileges from '${revoke_user}'"
      sync_sssd_across_cluster
      echo -e "\n${GREEN}${BOLD}[SUCCESS] Cluster-wide sudo access revoked for '${revoke_user}'.${NC}"
      break
    else
      echo -e "${RED}Invalid selection.${NC}"
    fi
  done

  pause_prompt
}

option_6_sudo_menu() {
  while true; do
    print_banner
    echo -e "${BOLD}6. CLUSTER-WIDE SUDO PRIVILEGE MANAGEMENT (${SUDO_GROUP})${NC}\n"

    local current_admins
    current_admins=$(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "cn=${SUDO_GROUP},${GROUPS_OU}" memberUid 2>/dev/null \
      | awk '/^memberUid:/ {printf "%s ", $2}')
    echo -e "  Current Sudo Admins : ${MAGENTA}${BOLD}${current_admins:-None}${NC}\n"

    echo -e "  ${BOLD}[1]${NC} Grant Sudo Access (Add a User to '${SUDO_GROUP}')"
    echo -e "  ${BOLD}[2]${NC} Revoke Sudo Access (Remove a User from '${SUDO_GROUP}')"
    echo -e "  ${BOLD}[0]${NC} Return to Main Menu"
    echo ""
    read -rp "  Choose an option [0-2]: " s_choice

    case "$s_choice" in
      1) grant_sudo_subflow ;;
      2) revoke_sudo_subflow ;;
      0) return ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
    esac
  done
}

# ==============================================================================
# MENU OPTION 7: LIST ALL LDAP USERS AND GROUPS
# ==============================================================================
option_7_list_users_and_groups() {
  print_banner
  echo -e "${BOLD}7. ALL LDAP USERS & POSIX GROUPS${NC}\n"
  log_action "INFO" "Viewed full summary of LDAP users and POSIX groups"

  echo -e "${CYAN}[LDAP Users]${NC}"
  printf "  %-18s %-8s %-8s %-24s %s\n" "USERNAME" "UID" "GID" "HOME DIRECTORY" "SUDO ACCESS"
  printf "  %-18s %-8s %-8s %-24s %s\n" "--------" "---" "---" "--------------" "-----------"

  mapfile -t users < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user list 2>/dev/null | sort)
  for u in "${users[@]}"; do
    local u_uid u_gid u_home u_sudo
    u_uid=$(id -u "$u" 2>/dev/null || echo "-")
    u_gid=$(id -g "$u" 2>/dev/null || echo "-")
    u_home=$(getent passwd "$u" 2>/dev/null | cut -d: -f6)
    if id -nG "$u" 2>/dev/null | grep -qw "$SUDO_GROUP"; then
      u_sudo="YES (${SUDO_GROUP})"
    else
      u_sudo="No"
    fi
    printf "  %-18s %-8s %-8s %-24s %s\n" "$u" "$u_uid" "$u_gid" "${u_home:--}" "$u_sudo"
  done

  echo -e "\n${CYAN}[LDAP POSIX Groups]${NC}"
  dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null | sort | while read -r grp; do
    getent group "$grp" 2>/dev/null | sed 's/^/  /' || echo "  ${grp} (LDAP entry only)"
  done

  pause_prompt
}

# ==============================================================================
# MENU OPTION 8: VIEW AUDIT LOGS
# ==============================================================================
option_8_view_audit_logs() {
  while true; do
    print_banner
    echo -e "${BOLD}8. AUDIT LOG VIEWER (${LOG_FILE})${NC}\n"

    local total_lines=0
    [[ -f "$LOG_FILE" ]] && total_lines=$(wc -l < "$LOG_FILE" | tr -d ' ')
    echo -e "  Log Location : ${CYAN}${LOG_FILE}${NC} (${total_lines} total entries)"
    echo ""
    echo -e "  ${BOLD}[1]${NC} View Last 30 Log Entries (All Events)"
    echo -e "  ${BOLD}[2]${NC} View Security & Account Changes Only ([AUDIT] / [WARN] / [ERROR])"
    echo -e "  ${BOLD}[3]${NC} Export Timestamped Copy of Audit Log to /tmp"
    echo -e "  ${BOLD}[0]${NC} Return to Main Menu"
    echo ""
    read -rp "  Choose an option [0-3]: " log_choice

    case "$log_choice" in
      1)
        echo -e "\n${CYAN}--- Last 30 Audit Log Entries ---${NC}"
        tail -n 30 "$LOG_FILE" 2>/dev/null || echo "No log entries found."
        pause_prompt
        ;;
      2)
        echo -e "\n${CYAN}--- Security, Sudo & Account Modification Events ---${NC}"
        grep -E "\[(AUDIT|WARN |ERROR)\]" "$LOG_FILE" 2>/dev/null | tail -n 30 || echo "No matching entries found."
        pause_prompt
        ;;
      3)
        local export_path="/tmp/cluster_ldap_audit_$(date '+%Y%m%d_%H%M%S').log"
        cp "$LOG_FILE" "$export_path" && chmod 0600 "$export_path"
        echo -e "${GREEN}[OK] Exported audit log to ${export_path}.${NC}"
        log_action "INFO" "Exported audit log snapshot to ${export_path}"
        pause_prompt
        ;;
      0) return ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
    esac
  done
}

# ==============================================================================
# MENU OPTION 9: REPAIR / SYNC SSSD SUDO & RFC2307BIS ACROSS ALL NODES
# ==============================================================================
option_9_repair_cluster_sudo() {
  print_banner
  echo -e "${BOLD}9. REPAIR & SYNC CLUSTER SSSD SUDO + RFC2307BIS MEMBERSHIPS${NC}\n"

  echo "This will:"
  echo "  1. Ensure '${SUDO_GROUP}' (GID ${SUDO_GID}) and '${SUDOERS_OU}' exist in 389 DS."
  echo "  2. Convert any legacy memberUid entries into rfc2307bis 'member' DNs across all groups."
  echo "  3. Configure 'sudo_provider = ldap', 'ldap_sudo_search_base', and 'sudoers: files sss'"
  echo "     on login-node and all reachable nodes (${CLUSTER_NODES[*]})."

  if ! confirm_action "Run cluster-wide LDAP sudo & SSSD repair now?"; then
    echo -e "${CYAN}Cancelled.${NC}"
    pause_prompt
    return
  fi

  ensure_ldap_sudo_policy

  mapfile -t all_groups < <(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null)
  for g in "${all_groups[@]}"; do
    repair_group_rfc2307bis_members "$g"
  done
  echo -e "${GREEN}[OK] Verified rfc2307bis 'member' DNs on all LDAP groups.${NC}"

  echo -e "\n${YELLOW}[SYNC] Configuring SSSD sudo & nsswitch across nodes...${NC}"
  configure_node_sssd_sudo "login-node"
  echo -e "  ${GREEN}✔${NC} login-node: SSSD + sudoers configured"

  for node in "${CLUSTER_NODES[@]}"; do
    if ping -c 1 -W 1 "$node" >/dev/null 2>&1; then
      if configure_node_sssd_sudo "$node"; then
        echo -e "  ${GREEN}✔${NC} ${node}: SSSD + sudoers configured"
      else
        echo -e "  ${YELLOW}!${NC} ${node}: Reachable, but SSH configuration skipped"
      fi
    else
      echo -e "  ${RED}✘${NC} ${node}: Offline / unreachable"
    fi
  done

  log_action "AUDIT" "Executed full cluster SSSD sudo & rfc2307bis group repair"
  echo -e "\n${GREEN}${BOLD}[SUCCESS] Cluster LDAP sudo configuration repaired and synced!${NC}"
  pause_prompt
}

# ==============================================================================
# MENU OPTION 10: VISUAL LDAP DIRECTORY TREE & CLUSTER ACCESS FLOW
# ==============================================================================
option_10_visual_ldap_tree() {
  print_banner
  echo -e "${BOLD}10. VISUAL LDAP DIRECTORY TREE (OUs, DNs, GROUPS, USERS & SUDO)${NC}\n"
  log_action "INFO" "Viewed visual LDAP directory tree"

  # Root Suffix Node
  echo -e "  ${CYAN}${BOLD}[ROOT SUFFIX] ${BASE_DN}${NC}"

  # Fetch all top-level OUs under BASE_DN
  mapfile -t ou_dns < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$BASE_DN" -s one "(objectClass=organizationalUnit)" dn 2>/dev/null \
    | awk '/^dn: / {sub(/^dn: /, ""); print}' | sort)

  local total_ous=${#ou_dns[@]}
  local ou_idx=0

  for ou_dn in "${ou_dns[@]}"; do
    ((ou_idx++))
    local ou_branch="├──"
    local ou_pipe="│  "
    if (( ou_idx == total_ous )); then
      ou_branch="└──"
      ou_pipe="   "
    fi

    local ou_name
    ou_name=$(echo "$ou_dn" | cut -d',' -f1)
    echo -e "  ${BLUE}${ou_branch}${NC} ${YELLOW}${BOLD}[OU] ${ou_name}${NC}  ${DIM}(DN: ${ou_dn})${NC}"

    # Branch 1: Users (posixAccount)
    if [[ "${ou_dn,,}" == "${PEOPLE_OU,,}" ]]; then
      mapfile -t user_lines < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$ou_dn" -s one "(objectClass=posixAccount)" dn uid uidNumber gidNumber 2>/dev/null \
        | awk '
          /^dn: / { if (u != "") print u "|" uid "|" gid "|" d; d=substr($0,5); u=""; uid=""; gid="" }
          /^uid: / { u=$2 }
          /^uidNumber: / { uid=$2 }
          /^gidNumber: / { gid=$2 }
          END { if (u != "") print u "|" uid "|" gid "|" d }
        ' | sort)

      local u_total=${#user_lines[@]}
      local u_i=0
      if (( u_total == 0 )); then
        echo -e "  ${BLUE}${ou_pipe}${NC} └── ${DIM}(empty)${NC}"
      else
        for line in "${user_lines[@]}"; do
          ((u_i++))
          local u_br="├──"
          (( u_i == u_total )) && u_br="└──"
          IFS='|' read -r u_name u_uid u_gid u_dn <<< "$line"
          local sudo_badge=""
          if id -nG "$u_name" 2>/dev/null | grep -qw "$SUDO_GROUP"; then
            sudo_badge=" ${MAGENTA}${BOLD}[SUDO]${NC}"
          fi
          echo -e "  ${BLUE}${ou_pipe}${NC} ${GREEN}${u_br}${NC} ${WHITE}${BOLD}${u_name}${NC} (UID:${u_uid}, GID:${u_gid})${sudo_badge}  ${DIM}DN: ${u_dn}${NC}"
        done
      fi

    # Branch 2: Groups (posixGroup)
    elif [[ "${ou_dn,,}" == "${GROUPS_OU,,}" ]]; then
      mapfile -t grp_lines < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$ou_dn" -s one "(objectClass=posixGroup)" dn cn gidNumber memberUid 2>/dev/null \
        | awk '
          /^dn: / { if (c != "") print c "|" g "|" m "|" d; d=substr($0,5); c=""; g=""; m="" }
          /^cn: / { c=$2 }
          /^gidNumber: / { g=$2 }
          /^memberUid: / { m = (m == "" ? $2 : m "," $2) }
          END { if (c != "") print c "|" g "|" m "|" d }
        ' | sort)

      local g_total=${#grp_lines[@]}
      local g_i=0
      if (( g_total == 0 )); then
        echo -e "  ${BLUE}${ou_pipe}${NC} └── ${DIM}(empty)${NC}"
      else
        for line in "${grp_lines[@]}"; do
          ((g_i++))
          local g_br="├──"
          local g_pipe="│  "
          if (( g_i == g_total )); then
            g_br="└──"
            g_pipe="   "
          fi
          IFS='|' read -r g_cn g_gid g_mem g_dn <<< "$line"
          local tag=""
          [[ "$g_cn" == "$SUDO_GROUP" ]] && tag=" ${MAGENTA}${BOLD}[CLUSTER SUDO GROUP]${NC}"
          echo -e "  ${BLUE}${ou_pipe}${NC} ${CYAN}${g_br}${NC} ${CYAN}${BOLD}${g_cn}${NC} (GID:${g_gid})${tag}  ${DIM}DN: ${g_dn}${NC}"
          if [[ -n "$g_mem" ]]; then
            echo -e "  ${BLUE}${ou_pipe}${NC} ${CYAN}${g_pipe}${NC} └── ${DIM}Members:${NC} ${WHITE}${g_mem//,/, }${NC}"
          fi
        done
      fi

    # Branch 3: Sudoers (sudoRole)
    elif [[ "${ou_dn,,}" == "${SUDOERS_OU,,}" ]]; then
      mapfile -t sudo_lines < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$ou_dn" -s one "(objectClass=sudoRole)" dn cn sudoUser sudoHost sudoCommand 2>/dev/null \
        | awk '
          /^dn: / { if (c != "") print c "|" su "|" sh "|" sc "|" d; d=substr($0,5); c=""; su=""; sh=""; sc="" }
          /^cn: / { c=$2 }
          /^sudoUser: / { su=$2 }
          /^sudoHost: / { sh=$2 }
          /^sudoCommand: / { sc=$2 }
          END { if (c != "") print c "|" su "|" sh "|" sc "|" d }
        ' | sort)

      local s_total=${#sudo_lines[@]}
      local s_i=0
      if (( s_total == 0 )); then
        echo -e "  ${BLUE}${ou_pipe}${NC} └── ${DIM}(no sudoRole rules)${NC}"
      else
        for line in "${sudo_lines[@]}"; do
          ((s_i++))
          local s_br="├──"
          (( s_i == s_total )) && s_br="└──"
          IFS='|' read -r s_cn s_usr s_hst s_cmd s_dn <<< "$line"
          echo -e "  ${BLUE}${ou_pipe}${NC} ${MAGENTA}${s_br}${NC} ${MAGENTA}${BOLD}${s_cn}${NC} [User:${s_usr} | Host:${s_hst} | Cmd:${s_cmd}]  ${DIM}DN: ${s_dn}${NC}"
        done
      fi

    # Branch 4: Any other OU (e.g., ou=services)
    else
      mapfile -t other_dns < <(ldapsearch -LLL -Q -H "$LDAPI_URI" -Y EXTERNAL -b "$ou_dn" -s one "(objectClass=*)" dn 2>/dev/null \
        | awk '/^dn: / {sub(/^dn: /, ""); print}' | sort)
      local o_total=${#other_dns[@]}
      local o_i=0
      if (( o_total == 0 )); then
        echo -e "  ${BLUE}${ou_pipe}${NC} └── ${DIM}(empty)${NC}"
      else
        for odn in "${other_dns[@]}"; do
          ((o_i++))
          local o_br="├──"
          (( o_i == o_total )) && o_br="└──"
          echo -e "  ${BLUE}${ou_pipe}${NC} ${DIM}${o_br} ${odn}${NC}"
        done
      fi
    fi
  done

  # Cluster Authentication & Sudo Flow Diagram
  echo -e "\n${CYAN}${BOLD}  [CLUSTER AUTHENTICATION & SUDO FLOW]${NC}"
  echo -e "  ┌─────────────────────────────────┐      LDAPS (636)      ┌────────────────────────────────────┐"
  echo -e "  │  ${WHITE}${BOLD}login-node (389 DS Master)${NC}     │ ────────────────────▶ │  ${WHITE}${BOLD}SSSD (nss, pam, sudo)${NC}             │"
  echo -e "  │  • ${BASE_DN}            │                       │  • Auth & POSIX IDs (10000-60000)  │"
  echo -e "  │  • NFS Export: ${SHARED_HOME_BASE}            │ ──── NFSv4 Mount ───▶ │  • Dynamic LDAP Sudo (${SUDO_GROUP}) │"
  echo -e "  └─────────────────────────────────┘                       └─────────────────┬──────────────────┘"
  echo -e "                                                                              │"
  echo -e "                                                                              ▼"
  echo -e "                                                            ${GREEN}[ ${CLUSTER_NODES[*]} ]${NC}"

  pause_prompt
}

# ==============================================================================
# VISUAL STARTUP MENU (VIEW STATUS OR BEGIN NEW LDAP SETUP)
# ==============================================================================
initial_entry_menu() {
  while true; do
    print_splash_logo

    local status_badge user_count group_count
    if is_ldap_running; then
      status_badge="${GREEN}${BOLD}● ONLINE (389 DS Active)${NC}"
      user_count=$(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" user list 2>/dev/null | wc -l | tr -d ' ')
      group_count=$(dsidm "$LDAP_INSTANCE" -b "$BASE_DN" posixgroup list 2>/dev/null | wc -l | tr -d ' ')
    else
      status_badge="${RED}${BOLD}● OFFLINE / NOT CONFIGURED${NC}"
      user_count="0"
      group_count="0"
    fi

    echo -e "  ${WHITE}Directory Service Status :${NC} ${status_badge}"
    echo -e "  ${WHITE}Managed Accounts Summary :${NC} ${CYAN}${user_count}${NC} LDAP Users  |  ${CYAN}${group_count}${NC} POSIX Groups"
    echo -e "  ${WHITE}Cluster Compute Nodes    :${NC} ${DIM}${CLUSTER_NODES[*]}${NC}"
    echo -e "${BLUE}  ------------------------------------------------------------------------${NC}\n"

    echo -e "  ${BOLD}[1]${NC} Display Current LDAP Status & Configuration"
    echo -e "  ${BOLD}[2]${NC} Enter Main LDAP Administration Menu"
    echo -e "  ${BOLD}[3]${NC} Begin a New LDAP Server Setup (Bootstrap 389 DS)"
    echo -e "  ${BOLD}[0]${NC} Exit"
    echo ""
    read -rp "  Select an option [0-3]: " init_choice

    case "$init_choice" in
      1) option_1_show_config ;;
      2)
        if is_ldap_running; then
          return
        else
          echo -e "\n  ${RED}[ERROR] LDAP service is not running. Choose Option [3] to set up LDAP first.${NC}"
          pause_prompt
        fi
        ;;
      3) initialize_new_ldap ;;
      0) echo -e "\n${CYAN}Exiting Cluster LDAP Administration Console.${NC}"; exit 0 ;;
      *) echo -e "\n  ${RED}Invalid option. Please choose 0-3.${NC}"; sleep 1 ;;
    esac
  done
}

# ==============================================================================
# MAIN ADMINISTRATION MENU (OPTIONS 1-11 + EXIT)
# ==============================================================================
main_menu() {
  while true; do
    print_banner
    echo -e "${BOLD}MAIN ADMINISTRATION MENU${NC}\n"
    echo -e "  ${BOLD}[1]${NC}  Display the current LDAP configuration and connection status"
    echo -e "  ${BOLD}[2]${NC}  List existing organizational units (OUs), groups, and common names (CNs)"
    echo -e "  ${BOLD}[3]${NC}  List users and inspect a selected user's details & group memberships"
    echo -e "  ${BOLD}[4]${NC}  Manage Groups (Add / Remove Group, Add / Remove Group Members)"
    echo -e "  ${BOLD}[5]${NC}  Manage Users (Create / Remove User, Password & Group Assignment)"
    echo -e "  ${BOLD}[6]${NC}  Manage Sudo Privileges (Add / Remove User in '${SUDO_GROUP}')"
    echo -e "  ${BOLD}[7]${NC}  List LDAP users and groups"
    echo -e "  ${BOLD}[8]${NC}  View & Export Audit Logs (${LOG_FILE})"
    echo -e "  ${BOLD}[9]${NC}  Repair & Sync Cluster SSSD Sudo + rfc2307bis Memberships"
    echo -e "  ${BOLD}[10]${NC} Visual LDAP Directory Tree (OUs, DNs, Groups, Users & Flow)"
    echo -e "  ${BOLD}[11]${NC} Return to the startup / main splash menu"
    echo -e "  ${BOLD}[0]${NC}  Exit"
    echo ""
    read -rp "  Enter your choice [0-11]: " main_choice

    case "$main_choice" in
      1) option_1_show_config ;;
      2) option_2_list_ous_groups ;;
      3) option_3_inspect_user ;;
      4) option_4_group_menu ;;
      5) option_5_user_menu ;;
      6) option_6_sudo_menu ;;
      7) option_7_list_users_and_groups ;;
      8) option_8_view_audit_logs ;;
      9) option_9_repair_cluster_sudo ;;
      10) option_10_visual_ldap_tree ;;
      11) initial_entry_menu ;;
      0) echo -e "\n${CYAN}Exiting Cluster LDAP Administration Tool.${NC}"; exit 0 ;;
      *) echo -e "\n  ${RED}Invalid choice. Please enter 0-11.${NC}"; sleep 1 ;;
    esac
  done
}

# ==============================================================================
# ENTRYPOINT
# ==============================================================================
require_root
init_logging
log_action "INFO" "Started Cluster LDAP Administration Console"
check_dependencies
initial_entry_menu
main_menu
__CLUSTER_LDAP_SCRIPT__