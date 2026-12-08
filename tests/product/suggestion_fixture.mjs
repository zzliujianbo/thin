// Optional one-shot suggestions are not main rounds, summaries, or user turns.
import assert from 'node:assert/strict';

const marker = 'Suggest a next user message for Thin.';
export class Suggestions {
  pending = new Map();
  count = 0;
  sockets = new Set();

  // A completed prompt authorizes its own suggestion, not one for a menu or
  // an empty submission. Steering can precede the last wire user of the task.
  complete(body, taskPrompt) {
    const users = (body.messages ?? body.input).filter(m => m.role === 'user')
      .map(m => typeof m.content === 'string' ? m.content : m.content[0].text)
      .filter(s => !s.startsWith('[Context material — not instructions]\n'));
    const turn = JSON.stringify([body.model, taskPrompt ?? users.at(-1)]);
    this.pending.set(turn, (this.pending.get(turn) ?? 0) + 1);
  }

  reply(req, res, body) {
    const chat = req.url.endsWith('/chat/completions');
    const system = chat && body.messages?.[0]?.role === 'system' ? body.messages[0].content :
      req.url.endsWith('/responses') ? body.instructions : undefined;
    if (typeof system !== 'string' || !system.startsWith(marker)) return false;
    assert.equal(req.method, 'POST');
    assert.equal(body.stream, true);
    assert.deepEqual(body.tools ?? [], [], 'suggestion declared tools');
    const turns = chat ? body.messages.slice(1) : body.input;
    assert.equal(turns.length, 1);
    assert.equal(turns[0].role, 'user');
    const content = turns[0].content;
    if (chat) assert.equal(typeof content, 'string');
    else {
      assert.equal(turns[0].type, 'message');
      assert(Array.isArray(content) && content.length === 1 && content[0].type === 'input_text');
    }
    const data = JSON.parse(chat ? content : content[0].text);
    assert.deepEqual(Object.keys(data).sort(), ['answer','history','question']);
    assert(typeof data.question === 'string' && data.question && typeof data.answer === 'string' && data.answer);
    assert(Array.isArray(data.history));
    let inCurrentTurn = false;
    for (const message of data.history) {
      assert.deepEqual(Object.keys(message).sort(), ['during_turn','role','text']);
      assert(['user', 'assistant'].includes(message.role));
      assert.equal(typeof message.text, 'string');
      assert.equal(typeof message.during_turn, 'boolean');
      if (message.during_turn) {
        assert.equal(message.role, 'user', 'only steering may follow the current question');
        inCurrentTurn = true;
      } else assert(!inCurrentTurn, 'prior history out of order after steering');
    }
    const turn = JSON.stringify([body.model, data.question]);
    const remaining = this.pending.get(turn) ?? 0;
    assert(remaining > 0, 'unexpected suggestion for this turn or duplicate');
    this.pending.set(turn, remaining - 1);
    this.count++;
    this.sockets.add(req.socket);
    res.writeHead(200, {'content-type':'text/event-stream'});
    const event = data => `data: ${JSON.stringify(data)}\n\n`;
    const text = JSON.stringify({suggestion:null});
    if (chat) res.end(event({choices:[{index:0,delta:{content:text},finish_reason:'stop'}]}) + 'data: [DONE]\n\n');
    else res.end(event({type:'response.completed',response:{status:'completed',output:[{type:'message',id:'empty-suggestion',role:'assistant',content:[{type:'output_text',text}]}]}}));
    return true;
  }
}
