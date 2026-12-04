// node --test lib/support-inboxes.test.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { INBOXES, START_FROM, startFromParam } from "./support-inboxes.ts";

test("each inbox is answered from its own address, as the backend's identityFor", () => {
  assert.deepEqual(INBOXES.dataprotection, {
    name: "Data protection",
    address: "dataprotection@help24.co.ke",
    from: "dataprotection@help24.co.ke",
    signature: "Help24 Data Protection",
  });
  assert.equal(INBOXES.security.from, "security@help24.co.ke");
  assert.equal(INBOXES.general.from, "support@help24.co.ke");
  assert.equal(INBOXES.general.signature, "Help24 Support");
});

test("New message can start from support@, security@ or dataprotection@, never info@", () => {
  assert.deepEqual([...START_FROM], ["support", "security", "dataprotection"]);
  assert.equal(startFromParam("dataprotection"), "dataprotection");
  assert.equal(startFromParam("security"), "security");
  assert.equal(startFromParam("general"), "support");
  assert.equal(startFromParam(undefined), "support");
  assert.equal(startFromParam(["dataprotection"]), "support");
});

test("no em dash in any inbox name or signature", () => {
  for (const inbox of Object.values(INBOXES)) {
    assert.ok(!/—/.test(inbox.name + inbox.signature), inbox.name);
  }
});
