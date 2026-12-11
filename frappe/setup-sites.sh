#!/usr/bin/env bash
# Creates the Frappe site with the product apps of COMPASS_APPS (REQ-110), its Keycloak login (REQ-003, REQ-032) and the access of the test users (REQ-008).
# Runs on every start of the stack, so every step must be safe to repeat.
set -euo pipefail
cd /home/frappe/frappe-bench

# A start with the same script, settings and apps as the last successful one has nothing to do (REQ-059). The apps count
# through their hooks, patches and DocTypes, which is what a new image changes for migrate, and through the __init__.py of
# their package, which holds the version: a release of an app whose after_migrate setup changed runs it (REQ-108). To run
# every step again, set COMPASS_FORCE_SETUP=1 or delete sites/.setup-fingerprint.
fingerprint_file=sites/.setup-fingerprint
dev_script=/setup-dev-users.sh # only the development stack mounts it (compose.override.yaml, REQ-093)
fingerprint="$({ cat "$0"; cat "$dev_script" 2>/dev/null || true; env | grep -E '^(COMPASS_|FRAPPE_|ADMIN_PASSWORD|DB_ROOT_PASSWORD)' | sort
  find apps -type f \( -name hooks.py -o -name patches.txt -o -path '*/doctype/*/*.json' \) -print0 | sort -z | xargs -0 cat; cat apps/*/*/__init__.py; } | sha256sum | cut -d' ' -f1)"
if [ -z "${COMPASS_FORCE_SETUP:-}" ] && [ "$(cat "$fingerprint_file" 2>/dev/null)" = "$fingerprint" ]; then
  echo "setup-sites: nothing changed since the last successful run, skipping every step"
  exit 0
fi

# shellcheck source=/dev/null
[ ! -f "$dev_script" ] || source "$dev_script"

# NLTK only downloads into an existing folder: the language data of the Helpdesk search (REQ-010) goes here.
mkdir -p sites/nltk_data

# run_console <site>: runs the Python from stdin in the console of the site. The console ends with status 0 after a Python error and
# its output used to go to /dev/null, so a failed step showed up only as a later check that failed, with nothing in the log. Now the
# output is kept, and a traceback in it is printed to stderr and fails the step.
run_console() {
  local output
  output="$(bench --site "$1" console 2>&1)"
  last_console_output="$output"
  if grep -q 'Traceback (most recent call last)' <<<"$output"; then
    printf '%s\n' "$output" >&2
    return 1
  fi
}

# setup_mailboxes <site>: one Email Account per mailbox of COMPASS_MAILBOXES (REQ-033, REQ-066), a JSON list of
# {name, append_to, address, login, password, smtp, imap} with the effective servers (customer/setup.sh builds it).
# Incoming mail of a mailbox with append_to is fetched by IMAP into that DocType (Helpdesk: HD Ticket, CRM: CRM Lead); one
# without it (no-reply) is SMTP only and the default outgoing account of Frappe. Empty means no mailbox at all; the development
# stack fills the list with its mock servers in /setup-dev-users.sh (REQ-093).
# Recreated on every start, like the Social Login Key, so a changed setting reaches existing sites.
# A mailbox whose DocType belongs to an app the site does not have (COMPASS_APPS, REQ-110) is skipped with a warning: Support needs
# Helpdesk, Sales needs CRM (REQ-113).
# shortcut: an account of a mailbox that left the list stays, delete it by hand.
setup_mailboxes() {
  local site="$1" output
  output="$(bench --site "$site" console 2>&1 <<'PYTHON'
import json, os
env = os.environ
raw = env.get("COMPASS_MAILBOXES", "")
boxes = json.loads(raw) if raw else []
for box in [box for box in boxes if box["append_to"] and not frappe.db.exists("DocType", box["append_to"])]:
    print(f"warning: mailbox {box['name']} delivers to {box['append_to']}, whose app is not installed: skipped")
    boxes.remove(box)
has_lead_switch = frappe.get_meta("Email Account").has_field("create_lead_from_incoming_email")
incoming_default_taken = False
for box in boxes:
    if frappe.db.exists("Email Account", box["name"]):
        frappe.delete_doc("Email Account", box["name"], force=1, ignore_permissions=True)
    smtp, imap, append_to = box["smtp"], box["imap"], box["append_to"]
    account = dict(
        doctype="Email Account", email_account_name=box["name"], email_id=box["address"], password=box["password"],
        login_id_is_different=1 if box["login"] else 0, login_id=box["login"],
        enable_outgoing=1, default_outgoing=0 if append_to else 1, smtp_server=smtp["host"], smtp_port=smtp["port"],
        use_tls=1 if smtp["security"] == "starttls" else 0, use_ssl_for_outgoing=1 if smtp["security"] == "ssl" else 0,
        always_use_account_email_id_as_sender=1,
    )
    if append_to:
        account.update(
            append_to=append_to, create_contact=1, enable_incoming=1, default_incoming=0 if incoming_default_taken else 1,
            use_imap=1, email_server=imap["host"], incoming_port=imap["port"],
            use_ssl=1 if imap["security"] == "ssl" else 0, use_starttls=1 if imap["security"] == "starttls" else 0,
            email_sync_option="UNSEEN", imap_folder=[{"folder_name": "INBOX", "append_to": append_to}],
        )
        incoming_default_taken = True
        if append_to == "CRM Lead" and has_lead_switch:
            account["create_lead_from_incoming_email"] = 1
    frappe.get_doc(account).insert(ignore_permissions=True)
if any(box["append_to"] == "HD Ticket" for box in boxes):
    frappe.db.set_single_value("HD Settings", "send_acknowledgement_email", 1)
frappe.db.commit()
print("MAILBOXES", sum(1 for box in boxes if frappe.db.exists("Email Account", {"email_account_name": box["name"], "email_id": box["address"]})), len(boxes))
PYTHON
)"
  # The console exits 0 on a Python error, so check the result: as many accounts as mailboxes. The console puts its prompt
  # ("In [7]: ") in front of a printed line, so the line is not matched from its start.
  printf '%s\n' "$output" | grep -Eq 'MAILBOXES ([0-9]+) \1$'
}

# drop_modules_removed_from_frappe <site>: a site from an older Frappe lists modules (Social, with the Energy Points) that the installed
# Frappe no longer has; the schema sync of migrate imports every listed module and stops with "No module named frappe.social".
drop_modules_removed_from_frappe() {
  local site="$1"
  run_console "$site" <<'PYTHON'
frappe.db.delete("Module Def", {"app_name": "frappe", "name": ["not in", frappe.get_module_list("frappe")]})
frappe.db.commit()
PYTHON
}

# install_apps <site>: the product apps that COMPASS_APPS names (REQ-110), all apps of the image when it is empty, then
# compass_sso (REQ-005: sign-out and session end through Keycloak) and compass_admin (REQ-087) last. compass_admin sets up each
# installed app in its hooks after_install and after_migrate (REQ-108). Frappe installs what an app needs first (required_apps:
# Helpdesk brings Telephony). An app already on the site stays; one taken off the list is not removed, that would delete data.
# The own apps of a customer image (REQ-111, listed in customer-apps.txt of the image) come after all product apps.
install_apps() {
  local site="$1" app apps required customer_apps
  read -ra customer_apps <<<"$(tr '\n' ' ' 2>/dev/null <customer-apps.txt || true)"
  read -ra apps <<<"${COMPASS_APPS:-$(printf '%s\n' frappe compass_sso compass_admin ${customer_apps[@]+"${customer_apps[@]}"} | grep -vxFf - sites/apps.txt | tr '\n' ' ')}"
  for app in "${apps[@]}" compass_sso compass_admin ${customer_apps[@]+"${customer_apps[@]}"}; do
    if ! bench --site "$site" list-apps 2>/dev/null | grep -q "^$app "; then
      bench --site "$site" install-app "$app"
    fi
  done
  [ -n "${COMPASS_APPS:-}" ] || return 0
  # An app taken off the list stays and stays reachable: say so. The apps a listed app requires (required_apps) count as listed.
  for app in "${apps[@]}"; do
    read -ra required <<<"$(sed -n 's/^required_apps *= *\[\(.*\)\]/\1/p' "apps/$app/$app/hooks.py" 2>/dev/null | tr -d "\"',")"
    apps+=(${required[@]+"${required[@]}"})
  done
  for app in $(bench --site "$site" list-apps 2>/dev/null | cut -d' ' -f1); do
    case " frappe compass_sso compass_admin ${apps[*]} ${customer_apps[*]-} " in *" $app "*) continue ;; esac
    echo "warning: $app is installed but not in COMPASS_APPS; it stays reachable at /$app." \
      "Remove it after a backup: bench --site $site uninstall-app $app (docs/customer-system.md)" >&2
  done
}

# setup_site <site> <client-secret>: the one site with its apps, a Social Login Key for the Keycloak client "frappe" in
# the realm libertalia, and the roles of the test users alice and bob that let them see everything in each app (REQ-008).
setup_site() {
  local site="$1" secret="$2"

  # A site whose creation was interrupted exists as a folder without its apps: --force repeats it.
  if ! bench --site "$site" list-apps 2>/dev/null | grep -q "^frappe "; then
    bench new-site "$site" --force --mariadb-user-host-login-scope='%' \
      --admin-password="$ADMIN_PASSWORD" --db-root-username=root \
      --db-root-password="$DB_ROOT_PASSWORD"
  fi
  install_apps "$site"
  # A new image brings new DocTypes and patches, but install-app only runs for an app the site lacks: a site made with an
  # older image (a slot, a customer system after an update) gets them here (REQ-047, the DocType Nextcloud Reference).
  drop_modules_removed_from_frappe "$site"
  bench --site "$site" migrate

  # The address the browser uses; Frappe builds the OAuth redirect address from it.
  bench --site "$site" set-config host_name "https://$site"

  # A new site starts with the scheduler off; the apps need their scheduled jobs (REQ-010), for example the
  # search index of Helpdesk.
  bench --site "$site" enable-scheduler

  # Keycloak is the only way in (REQ-004): no username/password login and no login link by email.
  bench --site "$site" execute frappe.db.set_single_value --args "['System Settings', 'disable_user_pass_login', 1]"
  bench --site "$site" execute frappe.db.set_single_value --args "['System Settings', 'login_with_email_link', 0]"
  # What the setup wizard would ask for, taken from the environment, so no wizard is needed (REQ-030): all users come
  # from Keycloak and get their roles there, the wizard's user step does not apply. A customer system sets these values
  # (later by its setup or Ansible); the defaults fit Germany. German is also the language of Keycloak and Nextcloud.
  # The values are data: the currency must be an existing Currency (a bad value raises before anything is written, and the check below fails).
  SETUP_LANGUAGE="${COMPASS_LANGUAGE:-de}" SETUP_COUNTRY="${COMPASS_COUNTRY:-Germany}" SETUP_TIMEZONE="${COMPASS_TIMEZONE:-}" \
  SETUP_CURRENCY="${COMPASS_CURRENCY:-EUR}" run_console "$site" <<'PYTHON'
import os
currency = os.environ["SETUP_CURRENCY"]
frappe.get_doc("Currency", currency)
frappe.db.set_single_value("System Settings", {"language": os.environ["SETUP_LANGUAGE"], "country": os.environ["SETUP_COUNTRY"],
                                               "setup_complete": 1})
# Only when asked for: a time zone on a new site stopped the Helpdesk search index from being built (tried on fresh
# sites, with Europe/Berlin; the cause is not known), so the default is to leave the zone of the site alone.
if os.environ["SETUP_TIMEZONE"] != "":
    frappe.db.set_single_value("System Settings", "time_zone", os.environ["SETUP_TIMEZONE"])
# Frappe 16 has no Global Defaults (that DocType belongs to ERPNext): the default currency is a default value.
frappe.db.set_default("currency", currency)
frappe.db.set_value("Currency", currency, "enabled", 1)
frappe.db.sql("update `tabInstalled Application` set is_setup_complete = 1")
frappe.db.commit()
PYTHON
  # The checks print what they saw when they fail: the console may end a failed step without a traceback.
  setup_complete="$(bench --site "$site" execute frappe.is_setup_complete 2>&1)"
  grep -qi true <<<"$setup_complete" || { printf 'is_setup_complete: %s\nconsole output of the step: %s\n' "$setup_complete" "$last_console_output" >&2; exit 1; }
  # The console exits 0 on a Python error: the currency must be set and enabled, else the value was bad.
  default_currency="$(bench --site "$site" execute frappe.db.get_default --args "['currency']" 2>&1)"
  grep -qF -- "${COMPASS_CURRENCY:-EUR}" <<<"$default_currency" || { printf 'default_currency: %s\nconsole output of the step: %s\n' "$default_currency" "$last_console_output" >&2; exit 1; }

  # The root of the site opens the overview of the apps (/start of compass_sso; Frappe 16 has no /apps), not the page "My Account" (REQ-008, REQ-032).
  bench --site "$site" execute frappe.db.set_single_value --args "['Website Settings', 'home_page', 'start']"
  run_console "$site" <<'PY'
ws = frappe.get_doc("Website Settings")
ws.set("route_redirects", [row for row in ws.route_redirects if row.source != "/"])
ws.append("route_redirects", {"source": "/", "target": "/start"})
ws.save()
frappe.db.commit()
PY

  # Recreate the key on every start, so a changed setting here reaches existing sites.
  if bench --site "$site" execute frappe.db.exists --args "['Social Login Key', 'keycloak']" | grep -q keycloak; then
    bench --site "$site" execute frappe.client.delete --kwargs "{'doctype': 'Social Login Key', 'name': 'keycloak'}"
  fi
  bench --site "$site" execute frappe.client.insert --kwargs "{'doc': {
      'doctype': 'Social Login Key',
      'social_login_provider': 'Custom',
      'provider_name': 'Keycloak',
      'enable_social_login': 1,
      'custom_base_url': 1,
      'client_id': 'frappe',
      'client_secret': '$secret',
      'base_url': 'https://auth$COMPASS_HOST_SUFFIX',
      'authorize_url': '/realms/libertalia/protocol/openid-connect/auth',
      'access_token_url': '/realms/libertalia/protocol/openid-connect/token',
      'redirect_url': '/api/method/compass_sso.callback.keycloak_login',
      'api_endpoint': '/realms/libertalia/protocol/openid-connect/userinfo',
      'auth_url_data': '{\"response_type\": \"code\", \"scope\": \"openid email profile\"}',
      'user_id_property': 'preferred_username',
      'sign_ups': 'Allow'}}"

  # The test users of the development stack (REQ-026, REQ-093); a customer system has no such script.
  ! declare -F setup_dev_users >/dev/null || setup_dev_users "$site"
}

site="${COMPASS_FRAPPE_LABEL:-team}$COMPASS_HOST_SUFFIX"
setup_site "$site" "$FRAPPE_CLIENT_SECRET"
# The mailboxes are optional and independent of the test users (REQ-066): COMPASS_MAILBOXES says which exist (the development stack sets it in setup-dev-users.sh, REQ-093).
setup_mailboxes "$site"
printf '%s\n' "$fingerprint" >"$fingerprint_file"
