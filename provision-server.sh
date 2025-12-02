#!/bin/bash

# sudo bash /mnt/c/Users/Brad/Projects/server-tools/provision-server.sh

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Read secrets from file
[ -f $SCRIPT_DIR/secrets.env ] && source $SCRIPT_DIR/secrets.env

# Function to detect WSL
is_wsl() {
    # Check /proc/version for "Microsoft" or "WSL"
    if grep -qiE "microsoft|wsl" /proc/version; then
        return 0  # True: Running under WSL
    fi

    # Some newer WSL builds set this environment variable
    if [ -n "$WSL_DISTRO_NAME" ]; then
        return 0
    fi

    return 1  # False: Not WSL
}


# Log file will be written here
logfile=./provision-server.log

if ! is_wsl; then
  # Config
  if [ -z "$hostname" ]; then
    read -p "Host Name: [server]" hostname
    hostname=${hostname:-server}
  fi
  if [ -z "$sshPort" ]; then
    read -p "SSH Port: [22] " sshPort
    sshPort=${sshPort:-22}
  fi
fi

user=${user:-brad}

# Create user
if ! id $user &>/dev/null; then
  adduser --gecos "" $user > /dev/null
  usermod -aG sudo $user > /dev/null
fi


## Update system
function update_system() 
{
  apt-get update
  apt-get upgrade -y
  apt-get install -y debconf-utils
  echo "apparmor apparmor/profiles_enabled boolean true" | debconf-set-selections
  export DEBIAN_FRONTEND=noninteractive
}

# Install Docker reliably on Ubuntu 24.04 (noble)
function setup_docker() {
    # Ensure required packages
    apt-get update
    apt-get install -y ca-certificates curl gnupg lsb-release

    # Determine codename and adjust if needed
    CODENAME=$(lsb_release -cs)
    if [ "$CODENAME" = "noble" ]; then
        echo "Ubuntu codename 'noble' detected; using 'jammy' for Docker repo"
        CODENAME="jammy"
    fi

    # Set up Docker GPG keyring
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --yes --dearmor -o /etc/apt/keyrings/docker.gpg

    # Add Docker repository
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu $CODENAME stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null

    # Update package index
    apt-get update

    # Install Docker packages
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

    # Add current user to docker group (replace $USER if needed)
    usermod -aG docker "$user"

    # Show versions
    echo "Docker installed:"
    docker --version
    docker compose version
}



# Install node
function setup_node()
{
  curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
  apt-get install -y nodejs
  node -v
  npm -v
}


# Setup SSH
function setup_ssh()
{
  apt-get install -y openssh-server
  mkdir -p /home/$user/.ssh/
  echo $userPubKey > /home/$user/.ssh/authorized_keys
  chmod 600 /home/$user/.ssh/authorized_keys
  chown $user:$user /home/$user/.ssh/authorized_keys
  sed -i \
    -e "s/^#\?Port .*/Port $sshPort/" \
    -e "s/^#\?PasswordAuthentication .*/PasswordAuthentication no/" \
    -e "s/^#\?PermitRootLogin .*/PermitRootLogin no/" \
    /etc/ssh/sshd_config

  if grep -q '^AllowUsers' /etc/ssh/sshd_config; then
      sed -i "s/^AllowUsers.*/AllowUsers $user/" /etc/ssh/sshd_config
  else
      echo "AllowUsers $user" | tee -a /etc/ssh/sshd_config >/dev/null
  fi
}

## Firewall
function setup_firewall()
{
  apt-get install -y ufw
  ufw limit $sshPort/tcp comment 'ssh'
  ufw delete allow OpenSSH
  ufw delete allow 22/tcp
  ufw allow 80/tcp comment 'http'
  ufw allow 443/tcp comment 'https'
  ufw logging on
  ufw --force enable
  systemctl enable --now ufw
}

## Logwatch
function setup_logwatch()
{
  apt-get install -y logwatch
  cat <<EOF > /etc/logwatch/conf/logwatch.conf
Output = mail
Format = html        # or text
MailTo = $email
MailFrom = $email
Detail = Med         # Low, Med, High
Service = All        # or specific services
Range = yesterday    # or Today
EOF
}

## Fail2Ban
function setup_fail2ban()
{
  apt-get install -y fail2ban
  NEW_SSHD=$(cat <<EOF
[sshd]
enabled = true
port    = $sshPort
filter  = sshd
logpath = /var/log/auth.log
maxretry = 5
bantime = 3600       # 1 hour
findtime = 600       # 10 minutes window
EOF
  )
  awk -v newblock="$NEW_SSHD" '
    BEGIN { inblock=0 }
    /^\[sshd\]/ { print newblock; inblock=1; next }
    /^\[/ && inblock==1 { inblock=0 }
    inblock==0 { print }
  ' /etc/fail2ban/jail.conf > /etc/fail2ban/jail.local
  sed -i \
    -e "s/^#\?destemail .*/destemail = $email/" \
    /etc/fail2ban/jail.local
  systemctl enable --now fail2ban
}

## Unattended Upgrades
function setup_unattended_upgrades()
{
  apt-get install -y unattended-upgrades
  sed -i -E "s|^(//)?Unattended-Upgrade::Mail .*|Unattended-Upgrade::Mail \"$email\";|" /etc/apt/apt.conf.d/50unattended-upgrades
}


## Setup Mail
function setup_mail()
{
  apt-get install -y mailutils msmtp msmtp-mta

  cat <<EOF > /etc/msmtprc
# Default settings
defaults
auto_from      off
auth           on
tls            on
tls_trust_file /etc/ssl/certs/ca-certificates.crt
syslog         on

# AWS SES configuration
account        ses
host           $smtpHost
port           587
from           $email
user           $smtpUser
password       $smtpPass

# Set default account
account default : ses

# Map local users to valid email addresses
aliases        /etc/aliases
EOF

  cat <<EOF > /etc/aliases
    root: $email
    default: $email
EOF

  cat <<EOF > /etc/mail.rc
set sendmail="/usr/bin/msmtp -t"
EOF

  chmod 640 /etc/msmtprc
  chown root:mail /etc/msmtprc
  touch /var/log/msmtp.log
  chown root:mail /var/log/msmtp.log
  chmod 666 /var/log/msmtp.log
}


## Host name
function setup_hostname()
{
  hostname "$hostname"
  echo "$hostname" | tee /etc/hostname > /dev/null
  if grep -q "127.0.1.1" /etc/hosts; then
      sed -i "s/127\.0\.1\.1.*/127.0.1.1\t$hostname/" /etc/hosts
  else
      echo "127.0.1.1 $hostname" | tee -a /etc/hosts > /dev/null
  fi
}

function run()
{
  echo -n "[ ] $1"
  echo $1 >> $logfile
  echo "------------------------" >> $logfile
  $2 >> $logfile 2>&1
  echo "" >> $logfile
  echo "" >> $logfile
  echo -e "\r[✓] $1"
}


run "update system" update_system
run "docker" setup_docker
run "node" setup_node

if ! is_wsl; then
  run "hostname" setup_hostname
  run "mail" setup_mail
  run "ssh" setup_ssh
  run "firewall" setup_firewall
  run "logwatch" setup_logwatch
  run "fail2ban" setup_fail2ban
  run "unattended upgrades" setup_unattended_upgrades
fi

## Finished
echo Done.  Please reboot.

