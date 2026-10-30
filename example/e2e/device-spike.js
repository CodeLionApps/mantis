// SPIKE: the app.test.js scenarios on a physical iPhone over USB, without Detox (it has no iOS device support).
// DEVICE=<hardware UDID> APP_ID=<bundle id> node --test e2e/device-spike.js
const { test, before, after } = require('node:test');
const { App, PORT, Locator, expect } = require('@codelionapps/mantis');
const { launchApp } = require('@codelionapps/mantis/device');

const target = { platform: 'ios', deviceId: process.env.DEVICE, appId: process.env.APP_ID };
const app = new App(PORT, 'ios', { usb: target.deviceId });
// Detox semantics: only views shown natively
const text = (t) => new Locator(app, { text: t }, { shown: true });
const id = (t) => new Locator(app, { testId: t }, { shown: true });

const launch = () => launchApp({ ...target, launchArgs: app.launchArgs });

before(() => app.start());
after(() => app.close());

const tests = {
  login: async () => {
    await text('Logowanie').tap();
    await id('email').fill('ala@example.com');
    await id('password').fill('sekret');
    await text('Zaloguj').tap();
    await expect(text('Cześć, Ala')).toBeVisible();
    await text('Wyloguj').tap();
    await expect(text('Logowanie')).toBeVisible();
  },
  counter: async () => {
    await text('Licznik').tap();
    for (let i = 0; i < 5; i++) await text('Dodaj').tap();
    await expect(text('Licznik: 5')).toBeVisible();
  },
  list: async () => {
    await text('Lista').tap();
    // tap scrolls a mounted target into view; FlatList mounts Element 60 only after a few drags
    for (let i = 0; i < 30 && !(await text('Element 60').resolve()); i++) {
      const list = await id('list').resolve();
      await app.native.call('Input.scroll', { tag: list.tag, dy: 400 });
      await app.settle();
    }
    await text('Element 60').tap();
    await expect(text('Wybrano: Element 60')).toBeVisible();
  },
  details: async () => {
    await text('Szczegóły').tap();
    await expect(text('Szczegóły produktu')).toBeVisible();
    await expect(text('Cena: 49 zł')).toBeVisible();
    await text('Wstecz').tap();
    await expect(text('Menu')).toBeVisible();
    await expect(text('Szczegóły produktu')).not.toBeVisible();
  },
  loading: async () => {
    await text('Ładowanie').tap();
    await text('Załaduj').tap();
    await expect(text('Załadowano 5 wyników')).toBeVisible({ timeout: 5000 });
    await expect(text('Wynik 5')).toBeVisible();
    await expect(id('spinner')).not.toBeVisible();
  },
  form: async () => {
    await text('Formularz').tap();
    await id('name-input').fill('Ala');
    await id('notify-switch').tap();
    await text('Zapisz').tap();
    await expect(text('Zapisano: Ala, powiadomienia: tak')).toBeVisible();
    await text('Zamknij').tap();
    await expect(text('Zapisano: Ala, powiadomienia: tak')).not.toBeVisible();
  },
};

for (const [name, fn] of Object.entries(tests))
  test(name, async () => {
    await app.relaunch(launch);
    await fn();
  });
