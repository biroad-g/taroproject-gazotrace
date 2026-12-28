// 自動アンロード用サービスワーカー
// Flutter の --pwa-strategy=none ビルドでは空ファイルが出力されるため、
// 旧バージョンのキャッシュが残らないよう自己解除するスクリプトを置いています。
self.addEventListener('install', function (event) {
  self.skipWaiting();
});

self.addEventListener('activate', function (event) {
  event.waitUntil(
    (async function () {
      try {
        const keys = await caches.keys();
        await Promise.all(keys.map(function (k) { return caches.delete(k); }));
      } catch (e) {}
      try {
        await self.registration.unregister();
      } catch (e) {}
      const clients = await self.clients.matchAll({ type: 'window' });
      clients.forEach(function (client) {
        if (client && client.navigate && client.url) {
          client.navigate(client.url);
        }
      });
    })()
  );
});
