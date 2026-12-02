#!/bin/sh
### BEGIN INIT INFO
# Provides:          ppp_reconnect
# Required-Start:    $remote_fs $all
# Required-Stop: 
# Default-Start:     2 3 4 5
# Default-Stop:
# Short-Description: Connects network at boot for providers other than Vodafone
# Description:       Check connection and connects or reboots device. Uses busybox nc.
### END INIT INFO

# can fix not also never connecting by switching cellular mode
# get current mode: GET http://192.168.0.1/goform/goform_get_cmd_process?cmd=net_select&multi_data=1 RESPONSE {"net_select":"NETWORK_auto"} or Only_LTE, Only_WCDMA, Only_GSM
# set cellular mode to 3g: POST http://192.168.0.1/goform/goform_set_cmd_process goformId=SET_BEARER_PREFERENCE&BearerPreference=Only_WCDMA RESPONSE {"result":"success"}
# set cellular mode to auto (default): POST http://192.168.0.1/goform/goform_set_cmd_process goformId=SET_BEARER_PREFERENCE&BearerPreference=NETWORK_auto RESPONSE {"result":"success"}

# can fix internet, when celular connected, but no data received from ISP
# get dial type mode: GET http://192.168.0.1/goform/goform_get_cmd_process?cmd=pdp_type RESPONSE {"pdp_type":"IP"} or IPv4v6, 
# set IPV4/IPV6: POST http://192.168.0.1/goform/goform_set_cmd_process goformId=SET_DIAL_IP_TYPE&ip_type=IP RESPONSE goformId=SET_DIAL_IP_TYPE&ip_type=IPv4v6

# what is that? sh -c qmi_simple_ril_test modem_port=rmnet0 input=/usr/bin/commandpipe output=/usr/bin/outputpipe data=/usr/bin/datapipe

# Author: 2020-05-02 cosote@gmail.com
# Update: 2024-12-06 Added smart reboot on internet loss

# Primary check, if internet is accessible
MYIP_SITE=http://icanhazip.com
# Alternative check, if internet is accessible
ALT_SITE=http://www.google.com
# Sleep inside loop
LOOP_SLEEP_SEC=5
# Additional check, that mobile connection is established
CONNECT_CHECK_SEC=120 # 2 Minutes
# Additional check, that internet is accessible
INTERNET_CHECK_SEC=300 # 5 Minutes
INTERNET_LONG_CHECK_SEC=1200 # 20 Minutes
INTERNET_ERROR_REBOOT_AT=3 # Reboot at 3 internet errors
# When device rebooted and cannot connect to internet, it will automatically reboot at
# $INTERNET_CHECK_SEC + $INTERNET_LONG_CHECK_SEC * ($INTERNET_ERROR_REBOOT_AT - 1), so approx. 45 Minutes
# When a internet connection had been established and stopped, it will reboot within 15 Minutes
HAD_ONCE_INTERNET=-1 # -1 for unknown, 0 for never had internet, 1 for internet access existed
HAS_INTERNET=0
CONNECTED=0
WAS_CONNECTED=0
# SMS check
SMS_CHECK_SEC=15

NOW=$(date +%s)

LAST_CYCLE=0
LAST_CONNECT_CHECK=0
NOT_CONNECTED_ADJUST_TIME=0
LAST_INTERNET_CHECK=$NOW
LAST_SMS_CHECK=$NOW
LAST_IP_ADDRESS=
INTERNET_ERROR=0
RESUME_CHECK_SEC=$(($LOOP_SLEEP_SEC + 60))
SEND_UPDATES=
# Email retry backoff: after a failed send wait MAIL_RETRY_MIN_SEC, doubling up to MAIL_RETRY_MAX_SEC
# (without it a failing SMTP server was retried every loop, i.e. every 5 seconds, burning mobile data)
MAIL_RETRY_MIN_SEC=300
MAIL_RETRY_MAX_SEC=3600
MAIL_RETRY_SEC=0
MAIL_NEXT_TRY=0
# shared with sms_email_forward.sh: no SMS forwarding until the time stored here
MAIL_FAIL_FILE=/var/run/sendmail.failed
# keep at most this many queued messages while email is failing
MAIL_QUEUE_MAX=20
IPTABLES=0 # Enable local SSH at 3rd cycle, set to 3 to disable SSH enablement

HOST="127.0.0.1"
H_HOST="Host: $HOST"
H_REFERER="Referer: http://$HOST/home.htm"
H_CONTENTTYPE="Content-Type: application/x-www-form-urlencoded"

DAILY_REBOOT=0 # If 1, enable daily reboot
DAILY_REBOOT_OFFSET=0 # Offset in Seconds for daily reboot, e.g. 3600 would reboot at 1:00am
DAILY_REBOOT_AT=0 # EPOCH when to reboot
LAUNCH_TIME=0 # Launch time of this script

queue_send_update() {
  SEND_UPDATES="$SEND_UPDATES|$1"
  # keep only the last MAIL_QUEUE_MAX messages
  if [[ $(echo "$SEND_UPDATES" | tr -cd '|' | wc -c) -gt $MAIL_QUEUE_MAX ]]; then
    SEND_UPDATES="|$(echo "$SEND_UPDATES" | tr '|' '\n' | grep -v '^$' | tail -n $MAIL_QUEUE_MAX | tr '\n' '|')"
  fi
}

mail_failed() {
  if [[ $MAIL_RETRY_SEC -eq 0 ]]; then MAIL_RETRY_SEC=$MAIL_RETRY_MIN_SEC; else MAIL_RETRY_SEC=$(($MAIL_RETRY_SEC * 2)); fi
  [[ $MAIL_RETRY_SEC -gt $MAIL_RETRY_MAX_SEC ]] && MAIL_RETRY_SEC=$MAIL_RETRY_MAX_SEC
  MAIL_NEXT_TRY=$(($(date +%s) + $MAIL_RETRY_SEC))
  echo "$MAIL_NEXT_TRY" > "$MAIL_FAIL_FILE"
  echo "$(date +%s): Sending email failed, next try in $MAIL_RETRY_SEC s"
}

mail_ok() {
  MAIL_RETRY_SEC=0
  MAIL_NEXT_TRY=0
  rm -f "$MAIL_FAIL_FILE"
}

# true while a failed email (here or in sms_email_forward.sh) asks to wait
mail_backoff() {
  [[ -f "$MAIL_FAIL_FILE" ]] && [[ $(date +%s) -lt $(cat "$MAIL_FAIL_FILE" 2>/dev/null || echo 0) ]]
}

send_update() {
  if [[ -f /etc/sendmail.sh ]] && [[ -f /etc/sendmail.conf ]]; then
    if [[ $HAS_INTERNET -eq 1 ]]; then
      sh /etc/sendmail.sh "$1" "$2"
      return $?
    else
      return 1
    fi
  fi
}

check_network_status() {
  RESULT=$(echo -ne "GET /goform/goform_get_cmd_process?cmd=ppp_status HTTP/1.0\n$H_HOST\n$H_REFERER\n$H_CONTENTTYPE\n\n" | nc $HOST 80 | grep -o "{.*}")
  echo "$RESULT" | sed -n 's/{"ppp_status":".*_\(connected\|disconnected\|connecting\)"}/\1/p'
  #msg="$NOW: $RESULT"
  #echo $msg
  #if [[ $(echo "$RESULT" | grep '{"ppp_status":".*_connected"}') ]]; then
  #  return 0
  #else
  #  return 1
  #fi
}

msg="$(date +%s): Running $0"
echo $msg
queue_send_update "$msg"

if [[ -f /etc/ppp_reconnect.conf ]]; then
  # load additional options like daily reboot or reboot if ping fails on clients
  source /etc/ppp_reconnect.conf
  if [[ $DAILY_REBOOT -eq 1 ]]; then
    msg="$(printf "Daily reboot after %02d:%02d is enabled\n" $(($DAILY_REBOOT_OFFSET / 3600)) $((($DAILY_REBOOT_OFFSET % 3600) / 60)))"
    echo $msg
    queue_send_update "$msg"
  fi
fi

while [ 1 ]
do
  sleep $LOOP_SLEEP_SEC

  # Check if system was rebooted or resumed from sleep or every 2 Minutes, that connection is established
  NOW=$(date +%s)
  if [[ $LAUNCH_TIME -eq 0 ]] && [[ $NOW -gt 1735689600 ]]; then
    # wait for updated time to initialize LAUNCH_TIME
    LAUNCH_TIME=$NOW
    if [[ $DAILY_REBOOT -eq 1 ]]; then
      DAILY_REBOOT_AT=$(($LAUNCH_TIME - ($LAUNCH_TIME % 86400) + $DAILY_REBOOT_OFFSET + ($LAUNCH_TIME % 86400 >= $DAILY_REBOOT_OFFSET ? 86400 : 0)))
    fi
  fi
  if [[ $(($NOW - $LAST_CYCLE)) -gt $RESUME_CHECK_SEC ]] || [[ $(($NOW - $LAST_CONNECT_CHECK)) -gt $CONNECT_CHECK_SEC ]]; then
    if [[ $(($NOW - $LAST_CYCLE)) -gt $RESUME_CHECK_SEC ]] && [[ $LAST_CYCLE -gt 0 ]]; then
      # device was resumed, adjust some variables for early notifications
      msg="$(date +%s): Device resumed"
      echo $msg
      queue_send_update "$msg"
      CONNECTED=0
      LAST_INTERNET_CHECK=$NOW
    fi
    # Check network
    NOT_CONNECTED_ADJUST_TIME=0
    WAS_CONNECTED=$CONNECTED
    PPP_STATUS=$(check_network_status)
    if ! [[ -z "$PPP_STATUS" ]] && [[ "$PPP_STATUS" != "connected" ]] && [[ "$PPP_STATUS" != "connecting" ]]; then
      CONNECTED=0
      # Connect network
      BODY="goformId=CONNECT_NETWORK"
      RESULT=$(echo -ne "POST /goform/goform_set_cmd_process HTTP/1.0\n$H_HOST\n$H_REFERER\n$H_CONTENTTYPE\nContent-Length: ${#BODY}\n\n${BODY}" | nc $HOST 80 | grep -o "{.*}")
      msg="$(date +%s): PPP status is $PPP_STATUS, reconnecting..."
      echo $msg
      queue_send_update "$msg"
      sleep 5
      # So, Re-check network status
      PPP_STATUS=$(check_network_status)
      if [[ "$PPP_STATUS" == "connected" ]]; then
        CONNECTED=1
      else
        CONNECTED=0
        # check again on next cycle
        NOT_CONNECTED_ADJUST_TIME=$(($CONNECT_CHECK_SEC - 1))
      fi
      msg="$(date +%s): PPP status is $PPP_STATUS"
      echo $msg
      queue_send_update "$msg"
    else
      CONNECTED=1
    fi
    LAST_CONNECT_CHECK=1
  fi

  # check internet and reboot if failing multiple times
  NOW=$(date +%s)
  if [[ $CONNECTED -gt $WAS_CONNECTED ]] || ([[ $(($NOW - $LAST_INTERNET_CHECK)) -gt $INTERNET_CHECK_SEC ]] && [[ $HAD_ONCE_INTERNET -ne 0 ]]) || ([[ $(($NOW - $LAST_INTERNET_CHECK)) -gt $INTERNET_LONG_CHECK_SEC ]] && [[ $HAD_ONCE_INTERNET -eq 0 ]]); then
    WAS_CONNECTED=$CONNECTED
    HAS_INTERNET=0
    if [[ $HAD_ONCE_INTERNET -lt 0 ]]; then HAD_ONCE_INTERNET=0; fi
    MY_IP=$(wget -q -T 5 -O - $MYIP_SITE 2>/dev/null)
    LAST_INTERNET_CHECK=1
    if [[ ${#MY_IP} -eq 0 ]]; then
      msg="$(date +%s): My ip address not available using $MYIP_SITE"
      echo $msg
      queue_send_update "$msg"
      # no IP received, check google.com
      TEST_INTERNET=$(wget -q -T 5 -O - $ALT_SITE 2>/dev/null)
      if [[ ${#TEST_INTERNET} -eq 0 ]]; then
        INTERNET_ERROR=$((INTERNET_ERROR + 1))
        echo "$(date +%s): Internet connection error count: $INTERNET_ERROR"
      else
        echo "$(date +%s): Internet verified using $ALT_SITE"
        MY_IP=$(wget -q -T 5 -O - $MYIP_SITE 2>/dev/null)
        INTERNET_ERROR=0
        HAD_ONCE_INTERNET=1
        HAS_INTERNET=1
      fi
    fi
    if [[ ${#MY_IP} -gt 0 ]]; then
      echo "$(date +%s): My ip address: $MY_IP"
      INTERNET_ERROR=0
      HAD_ONCE_INTERNET=1
      HAS_INTERNET=1
      if ! [[ "$LAST_IP_ADDRESS" = "$MY_IP" ]]; then
        queue_send_update "$(date +%s): New IP address assigned: $MY_IP"
      fi
      LAST_IP_ADDRESS=$MY_IP
    fi
    if [[ $INTERNET_ERROR -ge $INTERNET_ERROR_REBOOT_AT ]] || ([[ $DAILY_REBOOT -eq 1 ]] && [[ $NOW -ge $DAILY_REBOOT_AT ]]); then
      # reboot system
      INTERNET_ERROR=0
      HAS_INTERNET=0
      msg="$(date +%s): Rebooting system..."
      echo $msg
      reboot
      exit
    fi
  fi
  
  NOW=$(date +%s)
  if [[ $HAS_INTERNET -eq 1 ]] && [[ $(($NOW - $LAST_SMS_CHECK)) -gt $SMS_CHECK_SEC ]] && [[ -f /etc/sms_email_forward.sh ]] && [[ -f /etc/sendmail.conf ]]; then
    # while email is failing, SMS stay on the device and are forwarded later
    if ! mail_backoff; then
      sh /etc/sms_email_forward.sh
    fi
    LAST_SMS_CHECK=1
  fi

  # check sending updates (with backoff after failures)
  NOW=$(date +%s)
  if [[ $NOW -lt $MAIL_NEXT_TRY ]] || mail_backoff; then
    updates=
  else
    updates="$SEND_UPDATES"
    SEND_UPDATES=
  fi
  OIFS="$IFS"
  IFS='|'
  BODY=
  I=0
  for msg in $updates; do
    if ! [[ -z "$msg" ]]; then
      I=$((I + 1))
      if [[ $I -gt 1 ]]; then
        BODY="$BODY"$'\n'"$msg"
        LAST_MSG="$msg"
      else
        BODY="$msg"
      fi
    fi
  done
  if [[ $I -gt 0 ]]; then
    if [[ $I -eq 1 ]]; then
      if ! send_update "$BODY" "$BODY"; then
        # keep the messages queued meanwhile too
        SEND_UPDATES="$updates$SEND_UPDATES"
        mail_failed
      else
        mail_ok
      fi
    else
      if ! send_update "$LAST_MSG" "$BODY"; then
        SEND_UPDATES="$updates$SEND_UPDATES"
        mail_failed
      else
        mail_ok
      fi
    fi
  fi
  IFS="$OIFS"

  if [[ $IPTABLES -lt 3 ]]; then
    IPTABLES=$(($IPTABLES + 1))
    if [[ $IPTABLES -ge 3 ]]; then
      iptables -D INPUT -p tcp --dport 22 -j DROP 2>/dev/null
      iptables -D INPUT -p udp --dport 22 -j DROP 2>/dev/null
    fi
  fi
  
  # handle timeouts
  NOW=$(date +%s)
  if [[ $LAST_CONNECT_CHECK -eq 1 ]]; then
    LAST_CONNECT_CHECK=$(($NOW - $NOT_CONNECTED_ADJUST_TIME))
  fi
  if [[ $LAST_INTERNET_CHECK -eq 1 ]]; then
    LAST_INTERNET_CHECK=$NOW
  fi
  if [[ $LAST_SMS_CHECK -eq 1 ]]; then
    LAST_SMS_CHECK=$NOW
  fi
  LAST_CYCLE=$NOW

done
