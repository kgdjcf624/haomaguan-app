// polyfill mock 测试：node Tests/polyfill-test.js
"use strict";
const fs = require("fs");
const assert = require("assert");

global.window = global;
Object.defineProperty(global, "navigator", { value: {}, configurable: true });

const SERVICE = "0000ff00-0000-1000-8000-00805f9b34fb";
const WRITE = "0000ff02-0000-1000-8000-00805f9b34fb";
const NOTIFY = "0000ff01-0000-1000-8000-00805f9b34fb";
const calls = [];

global.webkit = {
  messageHandlers: {
    haomaguanBluetooth: {
      postMessage(msg) {
        calls.push(msg);
        const reply = (value) =>
          global.__haomaguanBluetoothResolve(msg.id, JSON.stringify({ ok: true, value }));
        if (msg.method === "requestDevice") {
          assert.strictEqual(msg.params.filters[0].namePrefix, "TP");
          reply({ id: "DEV-1", name: "TP00" });
        } else if (msg.method === "getDevices") {
          reply([{ id: "DEV-1", name: "TP00" }]);
        } else if (msg.method === "connect") {
          reply({ services: [{
            uuid: SERVICE.toUpperCase(),
            characteristics: [
              { uuid: WRITE, properties: { write: true, writeWithoutResponse: true } },
              { uuid: NOTIFY, properties: { notify: true } }
            ]
          }]});
        } else if (msg.method === "write") {
          assert.strictEqual(msg.params.valueBase64, Buffer.from([1, 2, 3]).toString("base64"));
          reply(null);
        } else {
          reply(null);
        }
      }
    }
  }
};

eval(fs.readFileSync(__dirname + "/../Haomaguan/Resources/polyfill.js", "utf8"));

(async () => {
  assert.ok(navigator.bluetooth, "navigator.bluetooth exists");
  const device = await navigator.bluetooth.requestDevice({
    filters: [{ namePrefix: "TP" }, { services: [SERVICE] }],
    optionalServices: [SERVICE]
  });
  assert.strictEqual(device.name, "TP00");

  const saved = await navigator.bluetooth.getDevices();
  assert.strictEqual(saved[0], device, "getDevices returns same device object");

  let disconnected = false;
  device.addEventListener("gattserverdisconnected", () => { disconnected = true; }, { once: true });

  const gatt = await device.gatt.connect();
  assert.strictEqual(gatt.connected, true);
  const svc = await gatt.getPrimaryService(SERVICE);
  assert.strictEqual(svc.uuid, SERVICE);
  const services = await gatt.getPrimaryServices();
  assert.strictEqual(services.length, 1);
  const writeChar = await svc.getCharacteristic(WRITE);
  const notifyChar = await svc.getCharacteristic(NOTIFY);
  const chars = await svc.getCharacteristics();
  assert.strictEqual(chars.length, 2);
  assert.strictEqual(writeChar.properties.writeWithoutResponse, true);

  let notified = null;
  notifyChar.addEventListener("characteristicvaluechanged", (ev) => {
    notified = Array.from(new Uint8Array(ev.target.value.buffer));
  });
  await notifyChar.startNotifications();
  global.__haomaguanBluetoothEvent(JSON.stringify({
    type: "characteristicvaluechanged", deviceId: "DEV-1",
    serviceUuid: SERVICE, characteristicUuid: NOTIFY,
    valueBase64: Buffer.from([9, 8]).toString("base64")
  }));
  assert.deepStrictEqual(notified, [9, 8]);

  await writeChar.writeValueWithoutResponse(new Uint8Array([1, 2, 3]));
  await writeChar.writeValueWithResponse(new Uint8Array([1, 2, 3]));
  await writeChar.writeValue(new Uint8Array([1, 2, 3]));
  await notifyChar.stopNotifications();

  await assert.rejects(() => gatt.getPrimaryService("00001800-0000-1000-8000-00805f9b34fb"));

  device.gatt.disconnect();
  global.__haomaguanBluetoothEvent(JSON.stringify({
    type: "gattserverdisconnected", deviceId: "DEV-1"
  }));
  assert.strictEqual(disconnected, true);
  assert.strictEqual(device.gatt.connected, false);

  console.log("polyfill mock test: ALL PASS, native calls =", calls.map(c => c.method).join(","));
})().catch((e) => { console.error(e); process.exit(1); });
