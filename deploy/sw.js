/* Hintergrunddienst für Push-Nachrichten (Rainäcker Hof).
   Er speichert nichts zwischen und verändert die App nicht. */
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));

self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (err) { d = { body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.title || 'Rainäcker Hof', {
    body: d.body || '',
    tag: d.tag || 'hof',
    icon: '/icon-192.png',
    data: { url: d.url || '/' }
  }));
});

self.addEventListener('notificationclick', e => {
  e.notification.close();
  // Ziel aus der Nachricht, z. B. https://…/#eier:hens:woche. Nur Adressen dieser Seite, sonst Startseite.
  let url = (e.notification.data && e.notification.data.url) || '/';
  try { const u = new URL(url, self.location.origin); url = u.origin === self.location.origin ? u.href : self.location.origin + '/'; }
  catch (err) { url = self.location.origin + '/'; }
  e.waitUntil((async () => {
    const all = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    // Nur ein Fenster der App selbst nehmen, nicht die Nachbar- oder Bezahl-Seite
    const app = all.find(c => { try { const p = new URL(c.url).pathname; return p === '/' || p === '/index.html'; } catch (err) { return false; } });
    if (app) {
      try { await app.focus(); } catch (err) {}
      app.postMessage({ type: 'open', url });
      return;
    }
    await self.clients.openWindow(url);
  })());
});
