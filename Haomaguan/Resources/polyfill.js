// 号码管原生壳：Web Bluetooth 子集 polyfill
// 只实现在线版 index.html 实际用到的 API：
// navigator.bluetooth.requestDevice / getDevices
// device.name / id / gatt.connected / gatt.connect() / gatt.disconnect()
// gatt.getPrimaryService() / getPrimaryServices()
// service.uuid / getCharacteristic() / getCharacteristics()
// characteristic.uuid / properties / value
// writeValue() / writeValueWithResponse() / writeValueWithoutResponse()
// startNotifications() / stopNotifications()
// characteristicvaluechanged / gattserverdisconnected 事件
(function () {
  "use strict";
  if (navigator.bluetooth && navigator.bluetooth.__haomaguanNative) return;

  var pending = new Map();
  var devices = new Map(); // deviceId -> BluetoothDevice
  var nextId = 1;

  function nativeCall(method, params) {
    return new Promise(function (resolve, reject) {
      var handler = window.webkit && window.webkit.messageHandlers &&
        window.webkit.messageHandlers.haomaguanBluetooth;
      if (!handler) {
        reject(new Error("原生蓝牙桥不可用，请在号码管 App 内打开"));
        return;
      }
      var id = "m" + (nextId++);
      var timer = setTimeout(function () {
        if (pending.delete(id)) reject(new Error("蓝牙操作超时：" + method));
      }, method === "requestDevice" ? 120000 : 30000);
      pending.set(id, { resolve: resolve, reject: reject, timer: timer });
      try {
        handler.postMessage({ id: id, method: method, params: params || {} });
      } catch (e) {
        clearTimeout(timer);
        pending.delete(id);
        reject(e);
      }
    });
  }

  // 原生层回调入口（参数是 JSON 字符串，避免注入转义问题）
  window.__haomaguanBluetoothResolve = function (id, json) {
    var entry = pending.get(id);
    if (!entry) return;
    pending.delete(id);
    clearTimeout(entry.timer);
    var payload;
    try { payload = JSON.parse(json); } catch (e) { entry.reject(e); return; }
    if (payload && payload.ok) entry.resolve(payload.value);
    else entry.reject(new Error((payload && payload.error) || "蓝牙操作失败"));
  };

  window.__haomaguanBluetoothEvent = function (json) {
    var ev;
    try { ev = JSON.parse(json); } catch (e) { return; }
    var device = devices.get(ev.deviceId);
    if (!device) return;
    if (ev.type === "gattserverdisconnected") {
      device.gatt.connected = false;
      device.dispatchEvent(new Event("gattserverdisconnected"));
    } else if (ev.type === "characteristicvaluechanged") {
      var ch = device.gatt._findCharacteristic(ev.serviceUuid, ev.characteristicUuid);
      if (!ch) return;
      var bytes = base64ToBytes(ev.valueBase64 || "");
      ch.value = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
      ch.dispatchEvent(new Event("characteristicvaluechanged"));
    }
  };

  function normalizeUuid(uuid) {
    if (typeof uuid === "number") {
      var hex = uuid.toString(16).padStart(8, "0");
      return hex + "-0000-1000-8000-00805f9b34fb";
    }
    var s = String(uuid).toLowerCase();
    if (/^[0-9a-f]{4}$/.test(s)) return "0000" + s + "-0000-1000-8000-00805f9b34fb";
    if (/^[0-9a-f]{8}$/.test(s)) return s + "-0000-1000-8000-00805f9b34fb";
    return s;
  }

  function bytesToBase64(bytes) {
    var binary = "";
    var chunk = 0x8000;
    for (var i = 0; i < bytes.length; i += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(binary);
  }

  function base64ToBytes(b64) {
    var binary = atob(b64);
    var bytes = new Uint8Array(binary.length);
    for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  }

  function toBytes(data) {
    if (data instanceof ArrayBuffer) return new Uint8Array(data);
    if (ArrayBuffer.isView(data)) {
      return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    }
    throw new TypeError("写入数据必须是 ArrayBuffer 或 TypedArray");
  }

  class BluetoothRemoteGATTCharacteristic extends EventTarget {
    constructor(service, info) {
      super();
      this.service = service;
      this.uuid = normalizeUuid(info.uuid);
      this.properties = info.properties || {};
      this.value = null;
    }
  }

  BluetoothRemoteGATTCharacteristic.prototype._write = function (data, withoutResponse) {
    var device = this.service.device;
    return nativeCall("write", {
      deviceId: device.id,
      serviceUuid: this.service.uuid,
      characteristicUuid: this.uuid,
      valueBase64: bytesToBase64(toBytes(data)),
      withoutResponse: !!withoutResponse
    }).then(function () { return undefined; });
  };
  BluetoothRemoteGATTCharacteristic.prototype.writeValue = function (data) {
    // Web Bluetooth 旧 API：有 write 属性走有响应，否则无响应
    return this._write(data, !this.properties.write && !!this.properties.writeWithoutResponse);
  };
  BluetoothRemoteGATTCharacteristic.prototype.writeValueWithResponse = function (data) {
    return this._write(data, false);
  };
  BluetoothRemoteGATTCharacteristic.prototype.writeValueWithoutResponse = function (data) {
    return this._write(data, true);
  };
  BluetoothRemoteGATTCharacteristic.prototype.startNotifications = function () {
    var self = this;
    return nativeCall("startNotifications", {
      deviceId: this.service.device.id,
      serviceUuid: this.service.uuid,
      characteristicUuid: this.uuid
    }).then(function () { return self; });
  };
  BluetoothRemoteGATTCharacteristic.prototype.stopNotifications = function () {
    var self = this;
    return nativeCall("stopNotifications", {
      deviceId: this.service.device.id,
      serviceUuid: this.service.uuid,
      characteristicUuid: this.uuid
    }).then(function () { return self; });
  };

  function BluetoothRemoteGATTService(device, info) {
    this.device = device;
    this.uuid = normalizeUuid(info.uuid);
    this.isPrimary = true;
    this._characteristics = (info.characteristics || []).map(function (c) {
      return new BluetoothRemoteGATTCharacteristic(this, c);
    }, this);
  }
  BluetoothRemoteGATTService.prototype.getCharacteristic = function (uuid) {
    var wanted = normalizeUuid(uuid);
    var found = this._characteristics.find(function (c) { return c.uuid === wanted; });
    if (found) return Promise.resolve(found);
    return Promise.reject(new Error("未找到特征 " + wanted));
  };
  BluetoothRemoteGATTService.prototype.getCharacteristics = function (uuid) {
    if (uuid === undefined) return Promise.resolve(this._characteristics.slice());
    var wanted = normalizeUuid(uuid);
    var found = this._characteristics.filter(function (c) { return c.uuid === wanted; });
    if (found.length) return Promise.resolve(found);
    return Promise.reject(new Error("未找到特征 " + wanted));
  };

  function BluetoothRemoteGATTServer(device) {
    this.device = device;
    this.connected = false;
    this._services = [];
  }
  BluetoothRemoteGATTServer.prototype.connect = function () {
    var self = this;
    return nativeCall("connect", { deviceId: this.device.id }).then(function (info) {
      self.connected = true;
      self._services = ((info && info.services) || []).map(function (s) {
        return new BluetoothRemoteGATTService(self.device, s);
      });
      return self;
    });
  };
  BluetoothRemoteGATTServer.prototype.disconnect = function () {
    var self = this;
    this.connected = false;
    nativeCall("disconnect", { deviceId: this.device.id }).catch(function () {});
    // 与 Web Bluetooth 一致：disconnect() 同步返回 undefined
    void self;
  };
  BluetoothRemoteGATTServer.prototype.getPrimaryService = function (uuid) {
    var wanted = normalizeUuid(uuid);
    var found = this._services.find(function (s) { return s.uuid === wanted; });
    if (found) return Promise.resolve(found);
    return Promise.reject(new Error("未找到服务 " + wanted));
  };
  BluetoothRemoteGATTServer.prototype.getPrimaryServices = function (uuid) {
    if (uuid === undefined) return Promise.resolve(this._services.slice());
    var wanted = normalizeUuid(uuid);
    var found = this._services.filter(function (s) { return s.uuid === wanted; });
    if (found.length) return Promise.resolve(found);
    return Promise.reject(new Error("未找到服务 " + wanted));
  };
  BluetoothRemoteGATTServer.prototype._findCharacteristic = function (serviceUuid, characteristicUuid) {
    var sUuid = normalizeUuid(serviceUuid);
    var cUuid = normalizeUuid(characteristicUuid);
    for (var i = 0; i < this._services.length; i++) {
      if (this._services[i].uuid !== sUuid) continue;
      var chars = this._services[i]._characteristics;
      for (var j = 0; j < chars.length; j++) {
        if (chars[j].uuid === cUuid) return chars[j];
      }
    }
    return null;
  };

  class BluetoothDevice extends EventTarget {
    constructor(info) {
      super();
      this.id = info.id;
      this.name = info.name || null;
      this.gatt = new BluetoothRemoteGATTServer(this);
    }
  }

  function deviceFromInfo(info) {
    var existing = devices.get(info.id);
    if (existing) {
      if (info.name) existing.name = info.name;
      return existing;
    }
    var device = new BluetoothDevice(info);
    devices.set(info.id, device);
    return device;
  }

  function serializeOptions(options) {
    options = options || {};
    return {
      acceptAllDevices: !!options.acceptAllDevices,
      filters: (options.filters || []).map(function (f) {
        return {
          name: f.name || null,
          namePrefix: f.namePrefix || null,
          services: (f.services || []).map(normalizeUuid)
        };
      }),
      optionalServices: (options.optionalServices || []).map(normalizeUuid)
    };
  }

  var bluetooth = {
    __haomaguanNative: true,
    requestDevice: function (options) {
      return nativeCall("requestDevice", serializeOptions(options)).then(deviceFromInfo);
    },
    getDevices: function () {
      return nativeCall("getDevices", {}).then(function (list) {
        return (list || []).map(deviceFromInfo);
      });
    }
  };

  try {
    Object.defineProperty(navigator, "bluetooth", {
      value: bluetooth, configurable: true, enumerable: true
    });
  } catch (e) {
    navigator.bluetooth = bluetooth;
  }
})();
