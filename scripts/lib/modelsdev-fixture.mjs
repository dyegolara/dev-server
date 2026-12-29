// Shared fixture HTTP server for settings API tests: a minimal models.dev
// payload with one openai model. argv[2] is the listen port (0 picks a free
// port) and the bound port is printed on stdout.
import http from 'node:http';

const port = Number.parseInt(process.argv[2] ?? '0', 10);
const host = process.argv[3] ?? '127.0.0.1';
if (!Number.isInteger(port) || port < 0 || port > 65535) {
  console.error('modelsdev-fixture: invalid port');
  process.exit(2);
}

const server = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({
    openai: {
      id: 'openai',
      models: {
        'fixture-476-model': {
          id: 'fixture-476-model',
          reasoning: true,
          reasoning_options: [{ type: 'effort', values: ['low', 'high'] }],
        },
      },
    },
  }));
});

server.listen(port, host, () => console.log(server.address().port));
