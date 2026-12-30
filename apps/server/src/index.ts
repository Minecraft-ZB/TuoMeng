import { createTuoMengApp } from './app.js';
import { ConfigError, loadConfig } from './config.js';

function main(): void {
  let config;
  try {
    config = loadConfig(process.env);
  } catch (err) {
    if (err instanceof ConfigError) {
      console.error(`[tuomeng-server] 启动配置校验失败：${err.message}`);
      process.exit(1);
    }
    throw err;
  }

  const { server } = createTuoMengApp(config);

  server.listen(config.port, config.host, () => {
    console.log(
      `[tuomeng-server] v${config.serverVersion} listening on http://${config.host}:${config.port} ` +
        `(devMode=${config.devMode}, livekitInternal=${config.livekitInternalUrl}, ` +
        `livekitPublic=${config.livekitPublicUrl}, maxMembersPerRoom=${config.maxMembersPerRoom})`,
    );
    if (config.devMode) {
      console.warn(
        '[tuomeng-server] WARNING: running with TUOMENG_ALLOW_DEV_DEFAULTS=true. ' +
          'Never expose dev defaults to the public internet.',
      );
    }
  });

  const shutdown = (signal: string) => {
    console.log(`[tuomeng-server] received ${signal}, shutting down gracefully...`);
    server.close(() => {
      process.exit(0);
    });
    const forceTimer = setTimeout(() => {
      process.exit(1);
    }, 5000);
    forceTimer.unref();
  };

  process.on('SIGINT', () => shutdown('SIGINT'));
  process.on('SIGTERM', () => shutdown('SIGTERM'));
}

main();
