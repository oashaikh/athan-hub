#!/usr/bin/env bash
# Installs Home Assistant (Docker) next to Athan Hub so prayers can play on an Echo
# through Alexa Media Player. Safe to rerun. Run as root on the Athan Hub machine.
#
# Before the first run: nothing. After it, sign in to Home Assistant at
# http://<host>:8123, add the Alexa Media Player integration, create a long-lived
# token and add the ATHAN_HA_ lines described in the README, then rerun this
# script to add the Home Assistant sensors, script and sidebar dashboard.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR=/var/lib/homeassistant
ENV_FILE=/etc/athan-hub/athan-hub.env
IMAGE=ghcr.io/home-assistant/home-assistant:stable

log() { printf '\n==> %s\n' "$*"; }
[[ "$(id -u)" == 0 ]] || { echo "Run as root" >&2; exit 1; }

# Debian's docker.io (20.10) cannot unpack Home Assistant's zstd image layers.
if ! command -v docker >/dev/null || [[ "$(docker version -f '{{.Server.Version}}' 2>/dev/null | cut -d. -f1)" -lt 23 ]]; then
  log "Installing Docker from download.docker.com"
  apt-get remove -y docker.io >/dev/null 2>&1 || true
  # shellcheck source=/dev/null
  . /etc/os-release
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$ID/gpg" | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/$ID $VERSION_CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io
  systemctl enable --now docker
fi

install -d -m 0755 "$CONFIG_DIR/custom_components" "$CONFIG_DIR/packages" "$CONFIG_DIR/themes" "$CONFIG_DIR/www/community" \
  "$CONFIG_DIR/media/athan/general" "$CONFIG_DIR/media/athan/fajr"

# Dashboard cards, pinned. card-mod is a frontend module so the theme can style every card.
fetch_card() {
  [[ -s "$CONFIG_DIR/www/community/$1" ]] || curl -fsSL -o "$CONFIG_DIR/www/community/$1" "$2"
}
fetch_card card-mod-4.2.1.js https://raw.githubusercontent.com/thomasloven/lovelace-card-mod/v4.2.1/card-mod.js
fetch_card layout-card-2.4.7.js https://raw.githubusercontent.com/thomasloven/lovelace-layout-card/v2.4.7/layout-card.js
fetch_card mushroom-5.2.3.js https://github.com/piitaya/lovelace-mushroom/releases/download/v5.2.3/mushroom.js
install -m 0644 "$SCRIPT_DIR/homeassistant/themes/athan_glass.yaml" "$CONFIG_DIR/themes/athan_glass.yaml"
install -m 0644 "$SCRIPT_DIR/homeassistant/www/athan-tv-nav.js" "$CONFIG_DIR/www/athan-tv-nav.js"
install -m 0644 "$SCRIPT_DIR/homeassistant/www/athan-list-card.js" "$CONFIG_DIR/www/athan-list-card.js"
install -m 0644 "$SCRIPT_DIR/homeassistant/www/athan-alexa-card.js" "$CONFIG_DIR/www/athan-alexa-card.js"
install -m 0644 "$SCRIPT_DIR/homeassistant/www/athan-quran-card.js" "$CONFIG_DIR/www/athan-quran-card.js"

if [[ ! -f "$CONFIG_DIR/custom_components/alexa_media/manifest.json" ]]; then
  log "Installing Alexa Media Player"
  tag="$(curl -fsSL https://api.github.com/repos/alandtse/alexa_media_player/releases/latest | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])')"
  tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/amp.zip" "https://github.com/alandtse/alexa_media_player/releases/download/$tag/alexa_media.zip"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$tmp/amp.zip" "$CONFIG_DIR/custom_components/alexa_media"
  rm -rf "$tmp"
fi

# WebRTC Camera gives the dashboard's camera card live video, sound and pan/tilt arrows.
# Its go2rtc only listens on this machine, so camera streams are not reshared on the network.
if [[ ! -f "$CONFIG_DIR/custom_components/webrtc/manifest.json" ]]; then
  log "Installing WebRTC Camera"
  tmp="$(mktemp -d)"
  curl -fsSL https://github.com/AlexxIT/WebRTC/archive/refs/tags/v3.6.1.tar.gz | tar xz -C "$tmp"
  cp -r "$tmp/WebRTC-3.6.1/custom_components/webrtc" "$CONFIG_DIR/custom_components/"
  rm -rf "$tmp"
fi
[[ -f "$CONFIG_DIR/go2rtc.yaml" ]] || printf 'api:\n  listen: 127.0.0.1:1984\nrtsp:\n  listen: 127.0.0.1:8554\n' > "$CONFIG_DIR/go2rtc.yaml"

# Packages hold the Athan Hub additions so configuration.yaml stays the default.
if [[ -f "$CONFIG_DIR/configuration.yaml" ]] && ! grep -q '^  packages:' "$CONFIG_DIR/configuration.yaml"; then
  printf '\nhomeassistant:\n  packages: !include_dir_named packages\n' >> "$CONFIG_DIR/configuration.yaml"
fi
if [[ -f "$CONFIG_DIR/configuration.yaml" ]] && ! grep -q 'card-mod-4.2.1.js' "$CONFIG_DIR/configuration.yaml"; then
  sed -i '/^frontend:/a\  extra_module_url:\n    - /local/community/card-mod-4.2.1.js' "$CONFIG_DIR/configuration.yaml"
fi
# The TV app cannot type a password with a remote, so a TV at ATHAN_HA_TV_IP is
# signed in as the owner without a login screen. Only that one address is trusted.
# trusted_networks must be listed first, or the frontend shows the login form anyway.
tv_ip="$(sed -n 's/^ATHAN_HA_TV_IP=//p' "$ENV_FILE" 2>/dev/null | head -n 1)"
if [[ -n "$tv_ip" && -f "$CONFIG_DIR/.storage/auth" ]] && ! grep -q 'trusted_networks' "$CONFIG_DIR/configuration.yaml"; then
  owner_id="$(python3 -c 'import json,sys; print(next(u["id"] for u in json.load(open(sys.argv[1]))["data"]["users"] if u.get("is_owner")))' "$CONFIG_DIR/.storage/auth")"
  sed -i "/^homeassistant:/a\\  auth_providers:\\n    - type: trusted_networks\\n      trusted_networks:\\n        - $tv_ip/32\\n      trusted_users:\\n        $tv_ip/32: $owner_id\\n      allow_bypass_login: true\\n    - type: homeassistant" "$CONFIG_DIR/configuration.yaml"
fi
# Athans are uploaded through Home Assistant's Media panel into media/athan/general
# and media/athan/fajr; athan-audio-sync publishes them for the Echo.
if [[ -f "$CONFIG_DIR/configuration.yaml" ]] && ! grep -q 'media_dirs:' "$CONFIG_DIR/configuration.yaml"; then
  sed -i '/^homeassistant:/a\  media_dirs:\n    local: /config/media' "$CONFIG_DIR/configuration.yaml"
fi
# nginx proxies port 80 to Home Assistant when ATHAN_HA_FRONT_DOOR=1.
if [[ -f "$CONFIG_DIR/configuration.yaml" ]] && ! grep -q '^http:' "$CONFIG_DIR/configuration.yaml"; then
  printf '\nhttp:\n  use_x_forwarded_for: true\n  trusted_proxies:\n    - 127.0.0.1\n    - ::1\n' >> "$CONFIG_DIR/configuration.yaml"
fi

ha_value() { sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | head -n 1; }
notify_service="$(ha_value ATHAN_HA_NOTIFY_SERVICE)"
audio_url="$(ha_value ATHAN_HA_AUDIO_URL)"
audio_url="${audio_url%%,*}"  # the on-demand script plays the first athan in the list
audio_url="${audio_url%%+*}"  # and only its first part
{
  printf '# Written by athan-hub deploy/setup-home-assistant.sh; edits are overwritten.\n'
  printf 'rest:\n'
  printf '  - resource: http://127.0.0.1:9000/api/timetable/next\n'
  printf '    scan_interval: 60\n'
  printf '    sensor:\n'
  printf '      - name: Next prayer\n'
  printf '        unique_id: athan_hub_next_prayer\n'
  printf '        icon: mdi:mosque\n'
  printf '        value_template: "{{ value_json.next.prayer | title if value_json.next else none }}"\n'
  printf '      - name: Next prayer time\n'
  printf '        unique_id: athan_hub_next_prayer_time\n'
  printf '        device_class: timestamp\n'
  printf '        value_template: "{{ value_json.next.at if value_json.next else none }}"\n'
  printf '  - resource_template: "http://127.0.0.1:9000/api/timetable/day?date={{ now().date() }}"\n'
  printf '    scan_interval: 900\n'
  printf '    sensor:\n'
  printf '      - name: Prayer times today\n'
  printf '        unique_id: athan_hub_prayer_times_today\n'
  printf '        icon: mdi:calendar-clock\n'
  printf '        value_template: "{{ value_json.date }}"\n'
  printf '        json_attributes:\n'
  printf '          - prayers\n'
  if [[ -n "$notify_service" ]]; then
    # Mirror each running Alexa timer into its own Home Assistant timer so the
    # dashboard can show live, second-by-second countdowns only while they run.
    # ponytail: four slots; raise ECHO_TIMER_SLOTS if more timers ever run at once.
    echo_slug="${notify_service#alexa_media_}"
    slots=4
    printf 'timer:\n'
    for i in $(seq 1 "$slots"); do
      printf '  echo_timer_%s:\n    name: Timer %s\n    icon: mdi:timer-outline\n' "$i" "$i"
    done
    printf 'automation:\n'
    printf '  - id: athan_hub_mirror_echo_timers\n'
    printf '    alias: Mirror the Echo timers\n'
    printf '    mode: restart\n'
    printf '    triggers:\n'
    printf '      - trigger: state\n'
    printf '        entity_id: sensor.%s_next_timer\n' "$echo_slug"
    printf '      - trigger: homeassistant\n'
    printf '        event: start\n'
    printf '    actions:\n'
    printf '      - variables:\n'
    printf '          ends: >-\n'
    printf "            {%% set ns = namespace(out=[]) %%}{%% for t in state_attr('sensor.%s_next_timer', 'sorted_active') or [] %%}{%% set left = (t.triggerTime / 1000 - as_timestamp(now())) | int %%}{%% if left > 0 %%}{%% set ns.out = ns.out + [left] %%}{%% endif %%}{%% endfor %%}{{ ns.out | sort }}\n" "$echo_slug"
    printf '      - repeat:\n'
    printf '          for_each: %s\n' "$(seq -s, 1 "$slots" | sed 's/^/[/; s/$/]/')"
    printf '          sequence:\n'
    printf '            - if: "{{ ends | count >= repeat.item }}"\n'
    printf '              then:\n'
    printf '                - action: timer.start\n'
    printf '                  target:\n'
    printf '                    entity_id: "timer.echo_timer_{{ repeat.item }}"\n'
    printf '                  data:\n'
    printf '                    duration: "{{ ends[repeat.item - 1] }}"\n'
    printf '              else:\n'
    printf '                - action: timer.cancel\n'
    printf '                  target:\n'
    printf '                    entity_id: "timer.echo_timer_{{ repeat.item }}"\n'
  fi
  # LG Developer Mode sessions expire after about 1000 hours and delete sideloaded
  # apps such as the Athan Hub TV app. Renew daily with the session token stored in
  # secrets.yaml (see tv/webos/README.md), and raise a notification if LG refuses.
  if grep -q '^lg_devmode_reset_url:' "$CONFIG_DIR/secrets.yaml" 2>/dev/null; then
    printf 'rest_command:\n'
    printf '  lg_devmode_reset:\n'
    printf '    url: !secret lg_devmode_reset_url\n'
    printf '    method: get\n'
    printf '    timeout: 30\n'
    printf 'automation lg_devmode:\n'
    printf '  - id: athan_hub_renew_lg_devmode\n'
    printf '    alias: Renew the LG Developer Mode session\n'
    printf '    triggers:\n'
    printf '      - trigger: time\n'
    printf '        at: "03:30:00"\n'
    printf '    actions:\n'
    printf '      - action: rest_command.lg_devmode_reset\n'
    printf '        response_variable: reset\n'
    # LG answers with a text/html content type, so the JSON arrives as a string.
    printf '      - if: "{{ reset.status != 200 or %s not in (reset.content | string) }}"\n' "'success'"
    printf '        then:\n'
    printf '          - action: persistent_notification.create\n'
    printf '            data:\n'
    printf '              title: LG Developer Mode renewal failed\n'
    printf '              message: "Open Developer Mode on the TV and press Extend, or the Athan Hub TV app will be removed. LG said: {{ reset.content }}"\n'
  fi
  tv_entity="$(ha_value ATHAN_HA_TV_ENTITY)"
  if [[ -n "$tv_entity" ]]; then
    # At each prayer, if the TV is on: show who is calling, mute it for the athan, unmute.
    tv_notify="${tv_entity#media_player.}"
    printf 'automation athan_tv:\n'
    printf '  - id: athan_hub_tv_prayer_alert\n'
    printf '    alias: Mute the TV for the athan\n'
    printf '    mode: single\n'
    printf '    triggers:\n'
    printf '      - trigger: time\n'
    printf '        at: sensor.next_prayer_time\n'
    printf '    conditions:\n'
    printf '      - condition: state\n'
    printf '        entity_id: %s\n' "$tv_entity"
    printf '        state: "on"\n'
    printf '    actions:\n'
    printf '      - variables:\n'
    printf "          prayer: \"{{ states('sensor.next_prayer') }}\"\n"
    printf '      - action: notify.%s\n' "$tv_notify"
    printf '        data:\n'
    printf '          message: "{{ prayer }}: athan is playing"\n'
    printf '      - action: media_player.volume_mute\n'
    printf '        target:\n'
    printf '          entity_id: %s\n' "$tv_entity"
    printf '        data:\n'
    printf '          is_volume_muted: true\n'
    printf '      - delay: "00:03:40"\n'
    printf '      - action: media_player.volume_mute\n'
    printf '        target:\n'
    printf '          entity_id: %s\n' "$tv_entity"
    printf '        data:\n'
    printf '          is_volume_muted: false\n'
  fi
  if [[ -n "$notify_service" && -n "$audio_url" ]]; then
    printf 'automation athan_voice:\n'
    printf '  - id: athan_hub_voice_trigger\n'
    printf '    alias: Play the athan when asked\n'
    printf '    mode: single\n'
    printf '    triggers:\n'
    printf '      - trigger: state\n'
    printf '        entity_id: media_player.%s\n' "${notify_service#alexa_media_}"
    printf '        attribute: last_called_summary\n'
    printf '    conditions:\n'
    # The skill handles "call to prayer" itself, including Athan Hub's own text commands.
    printf "      - condition: template\n"
    printf "        value_template: \"{{ trigger.to_state.attributes.last_called_summary | lower | regex_search('athan|adhan|azan|adan') and 'call to prayer' not in trigger.to_state.attributes.last_called_summary | lower }}\"\n"
    printf '    actions:\n'
    printf '      - action: script.play_athan_on_echo\n'
    printf 'script:\n'
    printf '  play_athan_on_echo:\n'
    printf '    alias: Play athan on the Echo\n'
    printf '    icon: mdi:mosque\n'
    printf '    sequence:\n'
    if [[ "$(ha_value ATHAN_HA_PLAYBACK)" == "skill" ]]; then
      # The private Alexa skill streams a random full-length athan (see alexa/README.md).
      printf '      - action: media_player.play_media\n'
      printf '        target:\n'
      printf '          entity_id: media_player.%s\n' "${notify_service#alexa_media_}"
      printf '        data:\n'
      printf '          media_content_id: ask call to prayer to play the athan\n'
      printf '          media_content_type: custom\n'
    else
      printf '      - action: notify.%s\n' "$notify_service"
      printf '        data:\n'
      printf '          message: <audio src="%s"/>\n' "$audio_url"
      printf '          data:\n'
      printf '            type: tts\n'
    fi
    # Type a command on the dashboard and the Echo carries it out as if it had been said.
    printf '  ask_alexa:\n'
    printf '    alias: Send to Alexa\n'
    printf '    icon: mdi:send\n'
    printf '    sequence:\n'
    printf "      - condition: template\n"
    printf "        value_template: \"{{ states('input_text.alexa_command') | trim | length > 0 }}\"\n"
    # "say ..." is spoken word for word; anything else is a command.
    printf "      - variables:\n"
    printf "          text: \"{{ states('input_text.alexa_command') | trim }}\"\n"
    printf '      - if: "{{ text | lower | regex_search(%s) }}"\n' "'^(say|announce|tell everyone)[ ,:]'"
    printf '        then:\n'
    printf '          - action: script.alexa_say\n'
    printf '            data:\n'
    printf "              message: \"{{ text | regex_replace('(?i)^(say|announce|tell everyone)[ ,:]+', '') }}\"\n"
    printf '        else:\n'
    printf '          - action: media_player.play_media\n'
    printf '            target:\n'
    printf '              entity_id: media_player.%s\n' "${notify_service#alexa_media_}"
    printf '            data:\n'
    printf '              media_content_id: "{{ text }}"\n'
    printf '              media_content_type: custom\n'
    printf '      - action: input_text.set_value\n'
    printf '        target:\n'
    printf '          entity_id: input_text.alexa_command\n'
    printf '        data:\n'
    printf '          value: ""\n'
    # The Echo reads a message out loud. With no message it reads the Ask Alexa box.
    printf '  alexa_say:\n'
    printf '    alias: Alexa, say this\n'
    printf '    icon: mdi:account-voice\n'
    printf '    mode: queued\n'
    printf '    fields:\n'
    printf '      message:\n'
    printf '        name: Message\n'
    printf '        selector:\n'
    printf '          text:\n'
    printf '    sequence:\n'
    printf "      - variables:\n"
    printf "          text: \"{{ (message | default('', true) or states('input_text.alexa_command')) | trim }}\"\n"
    printf '      - condition: template\n'
    printf '        value_template: "{{ text | length > 0 }}"\n'
    printf '      - action: notify.%s\n' "$notify_service"
    printf '        data:\n'
    printf '          message: "{{ text }}"\n'
    printf '          data:\n'
    printf '            type: tts\n'
    printf '      - if: "{{ message is not defined or not message }}"\n'
    printf '        then:\n'
    printf '          - action: input_text.set_value\n'
    printf '            target:\n'
    printf '              entity_id: input_text.alexa_command\n'
    printf '            data:\n'
    printf '              value: ""\n'
    printf 'input_text:\n'
    printf '  alexa_command:\n'
    printf '    name: Ask Alexa\n'
    printf '    icon: mdi:message-text-outline\n'
    printf '    max: 255\n'
  fi
  if [[ -n "$tv_entity" ]]; then
    # One-tap TV controls for the iPhone Control Centre, widgets and the Apple Watch,
    # which list scripts rather than dashboard buttons.
    printf 'script tv_remote:\n'
    tv_script() {
      printf '  %s:\n    alias: %s\n    icon: %s\n    sequence:\n      - action: %s\n        target:\n          entity_id: %s\n' "$1" "$2" "$3" "$4" "$tv_entity"
      [[ -z "${5:-}" ]] || printf '        data:\n          %s\n' "$5"
    }
    tv_script tv_power "TV power" mdi:power media_player.toggle
    tv_script tv_volume_up "TV volume up" mdi:volume-plus media_player.volume_up
    tv_script tv_volume_down "TV volume down" mdi:volume-minus media_player.volume_down
    tv_script tv_mute "TV mute" mdi:volume-mute media_player.volume_mute "is_volume_muted: \"{{ not state_attr('$tv_entity', 'is_volume_muted') }}\""
    tv_script tv_play_pause "TV play/pause" mdi:play-pause media_player.media_play_pause
  fi
  tv_mac="$(ha_value ATHAN_HA_TV_MAC)"
  if [[ -n "$tv_entity" && -n "$tv_mac" ]]; then
    # webOS TVs switch on over the network with a Wake-on-LAN packet; the webostv
    # integration asks for it through this trigger.
    printf 'wake_on_lan:\n'
    printf 'automation tv_power:\n'
    printf '  - id: athan_hub_tv_turn_on\n'
    printf '    alias: Turn on the TV\n'
    printf '    triggers:\n'
    printf '      - trigger: webostv.turn_on\n'
    printf '        entity_id: %s\n' "$tv_entity"
    printf '    actions:\n'
    printf '      - action: wake_on_lan.send_magic_packet\n'
    printf '        data:\n'
    printf '          mac: %s\n' "$tv_mac"
  fi
  # Put a reset CAM720 camera on Wi-Fi from the dashboard: the request file is picked
  # up on the host by camera-wifi.path, which uses this machine's Wi-Fi adapter.
  printf 'shell_command:\n'
  printf '  camera_wifi_request: "/config/athan/camera-wifi-request {{ ssid }} {{ password }}"\n'
  printf 'script camera:\n'
  printf '  camera_wifi_setup:\n'
  printf '    alias: Camera Wi-Fi setup\n'
  printf '    icon: mdi:cctv\n'
  printf '    description: Reset the camera until it beeps, then run this with your Wi-Fi details.\n'
  printf '    fields:\n'
  printf '      ssid:\n'
  printf '        name: Wi-Fi name\n'
  printf '        required: true\n'
  printf '        selector:\n'
  printf '          text:\n'
  printf '      password:\n'
  printf '        name: Wi-Fi password\n'
  printf '        required: true\n'
  printf '        selector:\n'
  printf '          text:\n'
  printf '            type: password\n'
  printf '    sequence:\n'
  printf '      - action: shell_command.camera_wifi_request\n'
  printf '        data:\n'
  printf '          ssid: "{{ ssid }}"\n'
  printf '          password: "{{ password }}"\n'
} > "$CONFIG_DIR/packages/athan_hub.yaml"
# Pan and tilt the CAM720 camera. Its ONVIF service only understands unprefixed SOAP,
# which Home Assistant's ONVIF integration does not send, so send it directly.
camera_ip="$(ha_value ATHAN_HA_CAMERA_IP)"
if [[ -n "$camera_ip" ]]; then
  {
    printf 'rest_command:\n'
    printf '  camera_ptz:\n'
    printf '    url: http://%s:8899/onvif/PTZ\n' "$camera_ip"
    printf '    method: post\n'
    printf '    content_type: application/soap+xml\n'
    printf '    payload: >-\n'
    printf '      <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope" xmlns:tt="http://www.onvif.org/ver10/schema"><s:Body>{{ body }}</s:Body></s:Envelope>\n'
    printf 'script camera_ptz:\n'
    printf '  camera_move:\n'
    printf '    alias: Move the camera\n'
    printf '    icon: mdi:pan\n'
    printf '    mode: restart\n'
    printf '    fields:\n'
    printf '      pan:\n'
    printf '        selector:\n'
    printf '          number: {min: -1, max: 1, step: 0.1}\n'
    printf '      tilt:\n'
    printf '        selector:\n'
    printf '          number: {min: -1, max: 1, step: 0.1}\n'
    printf '    sequence:\n'
    printf '      - action: rest_command.camera_ptz\n'
    printf '        data:\n'
    printf '          body: >-\n'
    printf '            <ContinuousMove xmlns="http://www.onvif.org/ver20/ptz/wsdl"><ProfileToken>profile_0</ProfileToken><Velocity><tt:PanTilt x="{{ pan | default(0) }}" y="{{ tilt | default(0) }}"/></Velocity></ContinuousMove>\n'
    printf '      - delay: 0.6\n'
    printf '      - action: rest_command.camera_ptz\n'
    printf '        data:\n'
    printf '          body: <Stop xmlns="http://www.onvif.org/ver20/ptz/wsdl"><ProfileToken>profile_0</ProfileToken><PanTilt>true</PanTilt></Stop>\n'
    # The flip buttons on each camera card turn the picture (and its PTZ arrows)
    # for every viewer, to match how the camera is mounted.
    printf 'input_boolean:\n'
    for lens in 1 2; do
      printf '  camera_flip_lens_%s:\n    name: Mirror camera lens %s\n    icon: mdi:flip-horizontal\n' "$lens" "$lens"
      printf '  camera_flip_v_lens_%s:\n    name: Flip camera lens %s upside down\n    icon: mdi:flip-vertical\n' "$lens" "$lens"
    done
  } > "$CONFIG_DIR/packages/athan_hub_camera.yaml"
else
  rm -f "$CONFIG_DIR/packages/athan_hub_camera.yaml"
fi
# A push to everyone else's phone when something goes on a family list. Phones
# come from each person's device trackers (device_tracker.x -> notify.mobile_app_x),
# so a new family member's phone is included once the Companion app is set up.
cat > "$CONFIG_DIR/packages/athan_hub_lists.yaml" <<'YAML'
# Written by athan-hub deploy/setup-home-assistant.sh; edits are overwritten.
automation lists:
  - id: athan_hub_list_item_added
    alias: Tell the family when something is added to a list
    mode: queued
    max: 50
    triggers:
      - trigger: event
        event_type: call_service
        event_data:
          domain: todo
          service: add_item
    actions:
      - variables:
          call: "{{ trigger.event.data.service_data }}"
          adder: "{{ trigger.event.context.user_id }}"
          entity: "{{ call.entity_id if call.entity_id is string else call.entity_id | first }}"
          list_name: "{{ state_attr(entity, 'friendly_name') or entity }}"
          # No signed-in person behind the call: it came from Alexa (see the mover below).
          who: "{{ states.person | selectattr('attributes.user_id', 'eq', adder) | map(attribute='name') | first | default('Alexa') }}"
          note: "{{ call.description | default('', true) }}"
          for_whom: "{{ note.splitlines()[0][1:] | trim if note.startswith('@') else '' }}"
          phones: >-
            {% set ns = namespace(out=[]) %}{% for p in states.person if p.attributes.user_id != adder %}{% for t in p.attributes.device_trackers | default([]) %}{% set ns.out = ns.out + ['mobile_app_' ~ t.split('.')[1]] %}{% endfor %}{% endfor %}{{ ns.out }}
      - repeat:
          for_each: "{{ phones }}"
          sequence:
            - action: "notify.{{ repeat.item }}"
              continue_on_error: true
              data:
                title: "{{ list_name }}"
                message: "{{ who }} added {{ call.item }}{{ ' for ' ~ for_whom if for_whom else '' }}"
                data:
                  group: family-lists
                  url: /home-dashboard/lists
                  clickAction: /home-dashboard/lists

  # "Alexa, add take the bins out for Judy to my to-do list" lands on Alexa's own
  # to-do list (Alexa Media Player 5.24+). Each item moves into To-do, under the
  # person named after "for", or Anyone; adding it there sends the push above.
  - id: athan_hub_alexa_todo_in
    alias: Move what Alexa puts on its to-do list into To-do
    mode: queued
    max: 20
    triggers:
      - trigger: state
        entity_id: todo.alexa_to_do_list
      - trigger: homeassistant
        event: start
    conditions:
      - "{{ states('todo.alexa_to_do_list') | int(0) > 0 }}"
    actions:
      - action: todo.get_items
        target:
          entity_id: todo.alexa_to_do_list
        data:
          status: needs_action
        response_variable: alexa
      - repeat:
          for_each: "{{ alexa['todo.alexa_to_do_list']['items'] }}"
          sequence:
            - variables:
                said: "{{ repeat.item.summary }}"
                who: >-
                  {% set ns = namespace(who='') %}{% for p in states.person | map(attribute='name') %}{% if said | regex_search('(?i)\\bfor ' ~ p ~ '(?=$|[\\s,.!?])') %}{% set ns.who = p %}{% endif %}{% endfor %}{{ ns.who }}
                item: >-
                  {{ (said | regex_replace('(?i)\\s*\\bfor ' ~ who ~ '(?=$|[\\s,.!?])', '') if who else said) | trim }}
            - action: todo.add_item
              target:
                entity_id: todo.to_do
              data:
                item: "{{ item }}"
                description: "{{ '@' ~ who if who else none }}"
            - action: todo.remove_item
              target:
                entity_id: todo.alexa_to_do_list
              data:
                item: "{{ repeat.item.uid }}"

  # What Alexa (voice or the Alexa app) adds to the shopping list never goes
  # through todo.add_item, so the push above misses it. The sensor below keeps
  # the list's items and whether the last change had no signed-in person behind it.
  - id: athan_hub_alexa_shopping_added
    alias: Tell the family what Alexa adds to the shopping list
    mode: queued
    max: 20
    triggers:
      - trigger: state
        entity_id: sensor.alexa_shopping_list_items
        attribute: names
    conditions:
      - "{{ trigger.to_state.attributes.by_alexa and trigger.from_state is not none }}"
    actions:
      - variables:
          before: "{{ trigger.from_state.attributes.names | default([], true) }}"
          added: "{{ trigger.to_state.attributes.names | reject('in', before) | list }}"
          phones: >-
            {% set ns = namespace(out=[]) %}{% for p in states.person %}{% for t in p.attributes.device_trackers | default([]) %}{% set ns.out = ns.out + ['mobile_app_' ~ t.split('.')[1]] %}{% endfor %}{% endfor %}{{ ns.out }}
      - condition: "{{ added | count > 0 }}"
      - repeat:
          for_each: "{{ phones }}"
          sequence:
            - action: "notify.{{ repeat.item }}"
              continue_on_error: true
              data:
                title: Shopping list
                message: "Alexa added {{ added | join(', ') }}"
                data:
                  group: family-lists
                  url: /home-dashboard/lists
                  clickAction: /home-dashboard/lists

template:
  - triggers:
      - trigger: state
        entity_id: todo.alexa_shopping_list
      - trigger: homeassistant
        event: start
    conditions:
      - "{{ states('todo.alexa_shopping_list') not in ['unknown', 'unavailable'] }}"
    actions:
      - action: todo.get_items
        target:
          entity_id: todo.alexa_shopping_list
        data:
          status: needs_action
        response_variable: alexa
    sensor:
      - name: Alexa shopping list items
        unique_id: athan_hub_alexa_shopping_list_items
        icon: mdi:cart-outline
        state: "{{ alexa['todo.alexa_shopping_list']['items'] | count }}"
        attributes:
          names: "{{ alexa['todo.alexa_shopping_list']['items'] | map(attribute='summary') | list }}"
          by_alexa: "{{ trigger.platform == 'state' and trigger.to_state.context.user_id is none }}"

  # The Lists cards' order for lists Home Assistant can't reorder (Alexa's shopping
  # list): "lists" maps each list to its items' uids, in order. Restored on restart.
  - triggers:
      - trigger: event
        event_type: athan_list_order
    sensor:
      - name: Athan list order
        unique_id: athan_hub_list_order
        icon: mdi:sort
        state: "{{ trigger.event.data.entity }}"
        attributes:
          lists: "{{ dict(this.attributes.lists | default({}), **{trigger.event.data.entity: trigger.event.data.order}) }}"

script:
  athan_list_order:
    alias: Save a list's order
    mode: queued
    fields:
      entity:
        description: The to-do list, such as todo.alexa_shopping_list
      order:
        description: Its items' uids, in order
    sequence:
      - event: athan_list_order
        event_data:
          entity: "{{ entity }}"
          order: "{{ order }}"
YAML
install -d -m 0700 "$CONFIG_DIR/athan"
cat > "$CONFIG_DIR/athan/camera-wifi-request" <<'SH'
#!/bin/sh
umask 077
printf '%s\n%s\n' "$1" "$2" > /config/athan/camera-wifi.tmp && mv /config/athan/camera-wifi.tmp /config/athan/camera-wifi.request
SH
chmod 0700 "$CONFIG_DIR/athan/camera-wifi-request"

# Ring talk: go2rtc needs its own Ring sign-in for two-way audio. These two
# scripts (buttons under the Ring video) run deploy/ring-login.py inside Home
# Assistant: the first sends Ring's code, the second finishes with it.
install -m 0700 "$SCRIPT_DIR/ring-login.py" "$CONFIG_DIR/athan/ring-login.py"
cat > "$CONFIG_DIR/packages/athan_hub_ring.yaml" <<'YAML'
# Written by athan-hub deploy/setup-home-assistant.sh; edits are overwritten.
shell_command:
  ring_talk_start: "python3 /config/athan/ring-login.py start {{ creds }}"
  ring_talk_finish: "python3 /config/athan/ring-login.py finish {{ code }}"
script ring_talk:
  ring_talk_sign_in:
    alias: Ring talk sign-in
    icon: mdi:doorbell-video
    description: Lets you talk through the Ring doorbell from the Cameras page. Ring then sends a code; enter it in Ring talk code.
    fields:
      email:
        name: Ring email
        required: true
        selector:
          text:
            type: email
      password:
        name: Ring password
        required: true
        selector:
          text:
            type: password
    sequence:
      - action: shell_command.ring_talk_start
        continue_on_error: true
        data:
          creds: "{{ {'email': email, 'password': password} | to_json | base64_encode }}"
        response_variable: result
      - action: persistent_notification.create
        data:
          notification_id: ring_talk
          title: Ring talk
          message: "{{ (result.stdout or result.stderr) if result is defined else 'The sign-in did not run.' }}"
  ring_talk_code:
    alias: Ring talk code
    icon: mdi:form-textbox-password
    description: The code Ring sent after Ring talk sign-in.
    fields:
      code:
        name: Code from Ring
        required: true
        selector:
          text:
    sequence:
      - action: shell_command.ring_talk_finish
        continue_on_error: true
        data:
          code: "{{ code | regex_replace('[^0-9]', '') }}"
        response_variable: result
      - action: persistent_notification.create
        data:
          notification_id: ring_talk
          title: Ring talk
          message: "{{ (result.stdout or result.stderr) if result is defined else 'The code was not checked.' }}"
YAML
# A Ring battery normally loses a percent or two a day. Something holding the
# live view open takes 6% an hour, which twice went unnoticed until the doorbell
# died. Warn when any Ring battery has fallen 8 points within three hours.
ring_batteries="$(python3 - "$CONFIG_DIR/.storage/core.entity_registry" <<'PY'
import json, sys
try:
    entities = json.load(open(sys.argv[1]))["data"]["entities"]
except OSError:
    entities = []
for entity in entities:
    if entity["platform"] == "ring" and entity["entity_id"].endswith("_battery") and not entity["disabled_by"]:
        print(entity["entity_id"])
PY
)"
if [[ -n "$ring_batteries" ]]; then
  alert_service="$(ha_value ATHAN_HA_ALERT_SERVICE)"
  {
    printf 'sensor:\n'
    for battery in $ring_batteries; do
      name="${battery#sensor.}"
      printf '  - platform: statistics\n    name: %s change\n    unique_id: athan_hub_%s_change\n' "${name//_/ }" "$name"
      printf '    entity_id: %s\n    state_characteristic: change\n    max_age:\n      hours: 3\n' "$battery"
    done
    printf 'automation ring_battery:\n'
    printf '  - id: athan_hub_ring_battery_drain\n'
    printf '    alias: Warn when a Ring battery drains fast\n'
    printf '    mode: single\n'
    printf '    triggers:\n'
    printf '      - trigger: numeric_state\n'
    printf '        entity_id:\n'
    for battery in $ring_batteries; do printf '          - %s_change\n' "$battery"; done
    printf '        below: -8\n'
    printf '    actions:\n'
    printf '      - variables:\n'
    printf '          text: "The {{ trigger.to_state.name | replace(%s, %s) }} has lost {{ trigger.to_state.state | float(0) | abs | round(0) }} points in three hours. Something is probably keeping its live view open: close any screen showing it, and restart Home Assistant if it carries on."\n' "' change'" "''"
    printf '      - action: persistent_notification.create\n'
    printf '        data:\n          notification_id: ring_battery\n          title: Ring battery is draining fast\n          message: "{{ text }}"\n'
    if [[ -n "$alert_service" ]]; then
      printf '      - action: notify.%s\n' "$alert_service"
      printf '        data:\n          title: Ring battery is draining fast\n          message: "{{ text }}"\n'
    fi
    printf '      - delay: "03:00:00"\n'  # one warning per drain, not one per percent
  } >> "$CONFIG_DIR/packages/athan_hub_ring.yaml"
fi

# --package-only: athan-audio-sync changed the athan URLs; reload the package's
# scripts and automations without restarting Home Assistant.
if [[ "${1:-}" == "--package-only" ]]; then
  token="$(ha_value ATHAN_HA_TOKEN)"
  for domain in script automation input_text shell_command rest_command template; do
    curl -fsS -o /dev/null -H "Authorization: Bearer $token" -X POST "http://127.0.0.1:8123/api/services/$domain/reload" || true
  done
  exit 0
fi

# --dashboard-only: rebuild the dashboards (after signing in to Ring, say)
# without restarting Home Assistant.
if [[ "${1:-}" != "--dashboard-only" ]]; then
  # Home Assistant moved http settings from YAML into .storage/http; once migrated the
  # YAML block is ignored, so set the proxy trust there too (with Home Assistant stopped).
  if [[ -f "$CONFIG_DIR/.storage/http" ]]; then
    docker stop homeassistant >/dev/null 2>&1 || true
    python3 - "$CONFIG_DIR/.storage/http" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as handle:
    store = json.load(handle)
store["data"]["stable"].update({"use_x_forwarded_for": True, "trusted_proxies": ["127.0.0.1", "::1"]})
with open(path, "w") as handle:
    json.dump(store, handle, indent=2)
PY
  fi

  if ! docker inspect homeassistant >/dev/null 2>&1; then
    log "Starting Home Assistant"
    docker pull -q "$IMAGE"
    docker run -d --name homeassistant --restart=unless-stopped --privileged --network=host \
      -e TZ="$(timedatectl show -p Timezone --value 2>/dev/null || echo Europe/London)" \
      -v "$CONFIG_DIR:/config" -v /run/dbus:/run/dbus:ro "$IMAGE" >/dev/null
  else
    docker restart homeassistant >/dev/null
  fi

  for _ in $(seq 1 60); do
    curl -fsS -o /dev/null http://127.0.0.1:8123/ && break
    sleep 5
  done
fi

token="$(ha_value ATHAN_HA_TOKEN)"
if [[ -n "$token" ]]; then
  log "Adding the Home and Athan Hub dashboards"
  web_port=80
  [[ "$(ha_value ATHAN_HA_FRONT_DOOR)" == 1 ]] && web_port=8080
  docker cp "$SCRIPT_DIR/homeassistant/home-dashboard.json" homeassistant:/tmp/home-dashboard.json
  docker exec -i -e T="$token" -e URL="http://$(hostname).local:$web_port/" homeassistant python3 - <<'PY'
import asyncio, json, os, aiohttp

async def main():
    async with aiohttp.ClientSession() as session, session.ws_connect("http://127.0.0.1:8123/api/websocket") as ws:
        await ws.receive_json()
        await ws.send_json({"type": "auth", "access_token": os.environ["T"]})
        if (await ws.receive_json())["type"] != "auth_ok":
            raise SystemExit("Home Assistant rejected ATHAN_HA_TOKEN")
        ids = iter(range(1, 100))

        async def call(message):
            message["id"] = next(ids)
            await ws.send_json(message)
            while True:
                reply = await ws.receive_json()
                if reply.get("id") == message["id"]:
                    return reply

        await call({"type": "config/core/update", "unit_system": "metric"})
        wanted = {
            "/local/community/layout-card-2.4.7.js": "module",
            "/local/community/mushroom-5.2.3.js": "module",
            "/local/athan-tv-nav.js?v=1": "module",
            "/local/athan-list-card.js?v=4": "module",
            "/local/athan-alexa-card.js?v=2": "module",
            "/local/athan-quran-card.js?v=10": "module",
            "https://fonts.googleapis.com/css2?family=Plus+Jakarta+Sans:wght@300;400;600;700&display=swap": "css",
        }
        # A resource is matched by its path, so a new ?v= replaces the old one
        # instead of loading both.
        have = {r["url"].split("?")[0]: r for r in (await call({"type": "lovelace/resources"}))["result"]}
        for url, res_type in wanted.items():
            old = have.get(url.split("?")[0])
            if old is None:
                await call({"type": "lovelace/resources/create", "url": url, "res_type": res_type})
            elif old["url"] != url and url.startswith("/local/athan-"):
                await call({"type": "lovelace/resources/update", "resource_id": old["id"], "url": url, "res_type": res_type})
        await call({"type": "call_service", "domain": "frontend", "service": "reload_themes"})
        await call({"type": "call_service", "domain": "frontend", "service": "set_theme",
                    "service_data": {"name": "Athan Glass", "mode": "light"}})
        await call({"type": "call_service", "domain": "frontend", "service": "set_theme",
                    "service_data": {"name": "Athan Glass", "mode": "dark"}})
        # The Lists view's family lists (the Shopping list is Home Assistant's own).
        # Each list's entity id comes from its name; reruns abort as already configured.
        headers = {"Authorization": "Bearer " + os.environ["T"]}
        flow_url = "http://127.0.0.1:8123/api/config/config_entries/flow"
        for name in ["To-do", "Chores", "Packing"]:
            async with session.post(flow_url, json={"handler": "local_todo"}, headers=headers) as reply:
                flow = await reply.json()
            if flow.get("type") == "form":
                async with session.post(f"{flow_url}/{flow['flow_id']}", json={"todo_list_name": name}, headers=headers) as reply:
                    await reply.read()

        home = json.load(open("/tmp/home-dashboard.json"))
        # Ring doorbells and cameras join the Cameras view once the Ring integration is
        # signed in: live video (with hold-to-talk when go2rtc has a Ring stream of the
        # same name, see docs/INSTALL.md) and every Ring control underneath.
        entities = (await call({"type": "config/entity_registry/list"}))["result"]
        ring = [e for e in entities if e["platform"] == "ring" and not e["disabled_by"] and not e.get("hidden_by")]
        cams = [e for e in ring if e["entity_id"].startswith("camera.")]
        cams = [e for e in cams if "live_view" in (e.get("translation_key") or e["entity_id"])] or cams

        def control(e):
            domain = e["entity_id"].split(".")[0]
            tile = {"type": "tile", "entity": e["entity_id"]}
            if domain == "number":
                tile["features"] = [{"type": "numeric-input", "style": "slider"}]
                tile["features_position"] = "inline"
            elif domain == "siren":
                tile["tap_action"] = {"action": "more-info"}  # no siren from a stray tap
                tile["icon_tap_action"] = {"action": "more-info"}
            elif domain in ("switch", "light"):
                tile["tap_action"] = {"action": "toggle"}
            return tile

        controls = [control(e) for e in ring if not e["entity_id"].startswith("camera.")
                    and (e.get("entity_category") != "diagnostic" or e["entity_id"].endswith("_battery"))]
        controls += [{"type": "tile", "entity": f"script.{name}", "tap_action": {"action": "more-info"},
                      "icon_tap_action": {"action": "more-info"}} for name in ("ring_talk_sign_in", "ring_talk_code")]
        ring_cards = []
        for cam in cams:
            slug = cam["entity_id"].split(".", 1)[1].removesuffix("_live_view")
            # go2rtc's stream of the same name comes from the Ring talk sign-in buttons below.
            video = {"type": "custom:cam720-talk-card", "stream": slug, "title": "Hold to talk",
                     "ready_delay": 0, "flip": False}
            ring_cards.append({"type": "vertical-stack", "cards": [video] + (
                [{"type": "grid", "columns": 1, "square": False, "cards": controls}] if controls and cam is cams[0] else [])})
        for view in home["views"]:
            if view["path"] == "cameras":
                view["cards"] += ring_cards

        # Alexa Media Player 5.24+ brings Alexa's own shopping and to-do lists in as
        # to-do lists named after the account. Fixed names let the lists package
        # (athan_hub_lists.yaml) refer to them.
        for e in entities:
            for kind in ("shopping_list", "to_do_list"):
                want = f"todo.alexa_{kind}"
                if (e["platform"] == "alexa_media" and e["entity_id"].startswith("todo.")
                        and e["entity_id"].endswith("_" + kind) and e["entity_id"] != want):
                    if (await call({"type": "config/entity_registry/update", "entity_id": e["entity_id"],
                                    "new_entity_id": want})).get("success"):
                        e["entity_id"] = want
        # The Shopping card shows Alexa's shopping list, so "Alexa, add carrots to the
        # shopping list" lands there.
        alexa_shopping = next((e["entity_id"] for e in entities if e["platform"] == "alexa_media"
                               and e["entity_id"].startswith("todo.") and not e["disabled_by"]
                               and e["entity_id"].endswith("_shopping_list")), None)
        if alexa_shopping:
            for view in home["views"]:
                for card in view.get("cards", []):
                    if card.get("type") == "custom:athan-list-card" and card.get("entity") == "todo.shopping_list":
                        card["entity"] = alexa_shopping

        existing = {d["url_path"] for d in (await call({"type": "lovelace/dashboards/list"}))["result"]}
        dashboards = {
            "home-dashboard": ("Home", "mdi:home-variant", home),
            "athan-hub": ("Athan Hub", "mdi:mosque", {"views": [{
                "title": "Athan Hub", "path": "athan-hub", "type": "panel",
                "cards": [{"type": "iframe", "url": os.environ["URL"], "aspect_ratio": "100%"}]}]}),
        }
        for url_path, (title, icon, config) in dashboards.items():
            if url_path not in existing:
                await call({"type": "lovelace/dashboards/create", "url_path": url_path, "title": title,
                            "icon": icon, "show_in_sidebar": True, "require_admin": False, "mode": "storage"})
            await call({"type": "lovelace/config/save", "url_path": url_path, "config": config})

        # Keep Home Assistant uncluttered: drop onboarding's empty example areas and Map
        # dashboard, and show only the Home and Athan Hub dashboards in the sidebar.
        devices = (await call({"type": "config/device_registry/list"}))["result"]
        used_areas = {d["area_id"] for d in devices if d["area_id"]}
        for area in (await call({"type": "config/area_registry/list"}))["result"]:
            if area["area_id"] in {"living_room", "kitchen", "bedroom"} and area["area_id"] not in used_areas:
                await call({"type": "config/area_registry/delete", "area_id": area["area_id"]})
        for dashboard in (await call({"type": "lovelace/dashboards/list"}))["result"]:
            if dashboard["url_path"] == "map":
                await call({"type": "lovelace/dashboards/delete", "dashboard_id": dashboard["id"]})
        hidden = ["lovelace", "energy", "history", "logbook", "map", "todo",
                  "climate", "light", "security", "maintenance", "home", "calendar"]
        await call({"type": "frontend/set_user_data", "key": "sidebar",
                    "value": {"panelOrder": ["home-dashboard", "athan-hub", "media-browser"], "hiddenPanels": hidden}})
        await call({"type": "frontend/set_user_data", "key": "core", "value": {"default_panel": "home-dashboard"}})

asyncio.run(main())
PY
else
  log "Next: sign in at http://$(hostname -I | awk '{print $1}'):8123, add Alexa Media Player, then set the ATHAN_HA_ lines and rerun"
fi

log "Home Assistant is ready at http://$(hostname -I | awk '{print $1}'):8123"
