---
name: o3-test-data
description: "Use when a review's app run or live check needs data on dev3 that may not exist: a user without a privilege, a patient with an active visit, an observation, a global property with a given value, or frontend config."
---

# O3 Test Data on dev3

dev3 (https://dev3.openmrs.org) is a shared demo server; other people use it while you work. Make the data a scenario needs, run the scenario, and then put dev3 back as you found it: void or retire every record you created, and set every global property you changed back to its old value.

## Workflow

1. **List what the scenario needs** before you call anything: each user, role, patient, visit, encounter, observation, order, metadata record, global property, and frontend config key. For each one, note whether the PR's code reads it.
2. **Reuse what dev3 has.** Drugs, concepts, locations, visit types, encounter types, and order types already exist; find them and use their uuids. Create a concept, a drug, or other shared metadata only when nothing on dev3 can stand in for it. Never add data to a patient or user you did not create.
3. **Create the rest** with the recipes below. Give every record you create a name, username, or identifier that starts with `hermes-<task id>`, so people on dev3 can see where it came from. Write down each uuid as you get it.
4. **Change global properties last,** just before the step that needs them, and restore them right after it (see Global properties).
5. **Run the scenario.**
6. **Clean up,** even when the scenario failed part way (see Cleanup). Check each record's final state with a GET.
7. **Report** each record you created, its uuid, and its final state (voided, retired, purged, or left over and why) in the `kanban_complete` summary. List each global property you changed with its old value and the value it has now.

## Calls

Make a session cookie first and send it on every call, so all calls run in one session:

```sh
B=https://dev3.openmrs.org/openmrs/ws/rest/v1
curl -s -c omrs.jar -u admin:Admin123 "$B/session" -o /dev/null
curl -s -b omrs.jar "$B/visittype?v=custom:(display,uuid)"
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/visit" -d '{...}'
```

Cut error bodies with `| head -c 500`; they carry a full stack trace.

`q=` does not search privileges or roles; it returns an empty list. Get a privilege by its name in the path (`$B/privilege/Add%20Orders`), and list roles with `$B/role?limit=100`. Get a global property by its name in the path too (`$B/systemsetting/<property>`); `q=` on global properties matches by prefix.

## Recipes

**A user without one privilege.** Copy an existing role's privileges, inherited ones included, and leave out the privilege under test. A role you build by guessing privileges breaks the chart in ways that have nothing to do with the PR.

```sh
curl -s -b omrs.jar "$B/role?v=custom:(name,inheritedRoles:(name),privileges:(name))&limit=100" > roles.json
P=$(python3 - <<'EOF'
import json
roles = {r["name"]: r for r in json.load(open("roles.json"))["results"]}
def privileges(name):
    role = roles[name]
    found = {p["name"] for p in role["privileges"]}
    for parent in role["inheritedRoles"] or []:
        found |= privileges(parent["name"])
    return found
print(json.dumps(sorted(privileges("Organizational: Doctor") - {"Add Orders"})))
EOF
)
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/role" \
  -d "{\"name\":\"hermes-<task id>-no-add-orders\",\"description\":\"PR review test data\",\"privileges\":$P}"
```

Then the user, with a new person. Read the password rules first (`$B/systemsetting/security.passwordMinimumLength` and the other `security.password*` properties); `Hermes-Test-2026` meets the defaults. A user who orders, signs, or enters encounters also needs a provider account.

```sh
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/user" -d '{"username":"hermes-<task id>","password":"Hermes-Test-2026","person":{"names":[{"givenName":"Hermes","familyName":"<task id>"}],"gender":"U"},"roles":["<role uuid>"]}'
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/provider" -d '{"person":"<the user person uuid>","identifier":"hermes-<task id>"}'
```

Check the user before the scenario: log in as them in a separate cookie jar and confirm the privilege is absent and the ones the chart needs are present.

```sh
curl -s -c user.jar -u 'hermes-<task id>:Hermes-Test-2026' "$B/session?v=custom:(authenticated,user:(privileges:(name)))"
```

**A patient with an active visit.** Get an identifier from the OpenMRS ID source, then create the patient and the visit. A visit without `startDatetime` starts now and stays active.

```sh
curl -s -b omrs.jar "$B/idgen/identifiersource?v=custom:(display,uuid)"
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/idgen/identifiersource/<source uuid>/identifier" -d '{}'
curl -s -b omrs.jar "$B/patientidentifiertype?v=custom:(display,uuid)"
curl -s -b omrs.jar "$B/location?tag=Login%20Location&v=custom:(display,uuid)"
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/patient" -d '{"person":{"names":[{"givenName":"Hermes","familyName":"<task id>"}],"gender":"F","birthdate":"1990-01-01"},"identifiers":[{"identifier":"<identifier>","identifierType":"<OpenMRS ID type uuid>","location":"<location uuid>","preferred":true}]}'
curl -s -b omrs.jar -H 'Content-Type: application/json' -X POST "$B/visit" -d '{"patient":"<patient uuid>","visitType":"<visit type uuid>","location":"<location uuid>"}'
```

**Observations.** Create an encounter in the visit that carries them: `POST $B/encounter` with `patient`, `encounterType`, `location`, `visit`, and `obs: [{"concept": "<uuid>", "value": ...}]`. Use an existing concept.

**Frontend config.** Do not change dev3's config. Write the keys the scenario needs to a JSON file in your task's directory and start the dev server with it: `yarn openmrs develop --backend https://dev3.openmrs.org --port <port> --config-file <file>`.

## Global properties

A global property is server-wide: every dev3 user sees your value while it is set. Keep the change as short as the scenario allows.

```sh
curl -s -b omrs.jar "$B/systemsetting/<property>?v=custom:(property,value,uuid)"
```

- **The property exists:** write down its value, set yours with `POST $B/systemsetting/<property>` and `{"value":"<new>"}`, run the step that needs it, then POST the old value back.
- **The property does not exist** (the GET answers "Object with given uuid doesn't exist"): create it with `POST $B/systemsetting` and `{"property":"<property>","value":"<new>"}`, run the step, then remove it with `DELETE $B/systemsetting/<property>?purge=true`.

Restore before anything else that can fail, and confirm with a GET that the value matches what you wrote down. If the restore fails, call `kanban_block` with the property and its old value after you post the review.

## Cleanup

Void or retire each record you created, newest first, with `DELETE $B/<resource>/<uuid>?reason=hermes%20review%20cleanup` (orders and encounters, visit, patient, provider, user, then metadata). Voided and retired records stay in the database but leave every list and search; a retired user can no longer log in.

| Record | DELETE without `purge` | Check |
| --- | --- | --- |
| Visit, encounter, observation, patient | voids it; voiding an encounter also voids its observations | `voided: true` |
| Provider, user, concept, other metadata | retires it | `retired: true` |
| Role | does nothing | the role cannot be retired: remove it from your user (`POST $B/user/<uuid>` with `{"roles":[]}`), then `DELETE $B/role/<uuid>?purge=true` |
| Global property | not used | see Global properties |

Use `purge=true` only for a role and for a global property you created. Never void, retire, or purge a record you did not create, even one named like yours.

## Common mistakes

- `q=` on privileges or roles, then concluding the record does not exist.
- A role built from a guessed privilege list, so the chart fails for another reason and the scenario proves nothing.
- A user without a provider account, so ordering fails with an error the PR did not cause.
- A new concept or drug when dev3 already has one.
- A global property left changed after the step that needed it, or a cleanup skipped because the scenario failed.
