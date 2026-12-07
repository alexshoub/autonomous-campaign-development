// chat-send-campaign.js — campaign variant of chat-send-pilot.js.
// Same wire contract (RuntimeClient + structured send mutation, clientOperationId
// ^\d{13}-[32 hex]$, expectedRuntimeFence null accepted). Pins:
//   - ORCA_ASAR_DIR / ORCA_USER_DATA_PATH / CAMPAIGN_CHAT_ID MUST be set (no defaults);
//   - the target session MUST equal CAMPAIGN_CHAT_ID — refused before any network call.
const crypto = require('crypto');
const ASAR = process.env.ORCA_ASAR_DIR;
const PROFILE = process.env.ORCA_USER_DATA_PATH;
const PINNED = process.env.CAMPAIGN_CHAT_ID;
if (!ASAR || !PROFILE || !PINNED) {
  console.error('REFUSED: ORCA_ASAR_DIR / ORCA_USER_DATA_PATH / CAMPAIGN_CHAT_ID must all be set (campaign-chat.env)');
  process.exit(3);
}
const fenceArg = process.argv[4];
// explicit numeric validation BEFORE the asar require: Number("12a3") is NaN and would
// serialize null — malformed fence is a usage error (exit 2, controller contract), and
// a validation error must not depend on the asar tree being loadable.
let fence = null;
if (fenceArg && fenceArg !== 'null') {
  if (!/^-?\d+$/.test(fenceArg)) {
    console.error(`USAGE ERROR: expectedRuntimeFence must be an integer or 'null', got '${fenceArg}'`);
    process.exit(2);
  }
  fence = Number(fenceArg);
}
const { RuntimeClient } = require(ASAR + '/out/cli/runtime/client.js');
const mutation = require(ASAR + '/out/shared/agent-session/requests/structured-agent-session-send-mutation.js');

const opId = () => `${Date.now()}-${crypto.randomBytes(16).toString('hex')}`;

(async () => {
  const sessionId = process.argv[2];
  const text = process.argv[3];
  if (sessionId !== PINNED) {
    console.error(`REFUSED: target ${sessionId} != pinned CAMPAIGN_CHAT_ID ${PINNED}`);
    process.exit(3);
  }
  const client = new RuntimeClient();
  const body = mutation.structuredAgentSessionSendBody(text, []);
  const message = { sessionId, clientOperationId: opId(), expectedRuntimeFence: fence, body };
  const m = mutation.structuredAgentSessionMessageSendMutation(message);
  try {
    const res = await client.call('agentSession.send', { envelope: m.envelope, body: m.body }, {});
    const s = JSON.stringify(res.result ?? res);
    if (s.includes('"refusal"')) {
      console.error('REFUSED:', s.slice(0, 300));
      process.exit(1);
    }
    console.log('SENT ok:', s.slice(0, 250));
    process.exit(0);
  } catch (e) {
    console.error('ERR:', e.code || '', (e.message || '').slice(0, 200));
    if (e.data) console.error('data:', JSON.stringify(e.data).slice(0, 400));
    process.exit(1);
  }
})();
