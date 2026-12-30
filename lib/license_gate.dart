import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kLicenseKey = 'license.key.v1';
const String _kLicenseExpiry = 'license.expiresAt.v1';
const String _kLicenseDevice = 'license.device.v1';

class LicenseAuthException implements Exception {
  LicenseAuthException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 授权门禁：与「果果聚合」共用同一套授权后台与同一授权码。
/// 设备标识与果果聚合一致（安卓 ANDROID_ID → "and-<id>"），
/// 同一台手机上安装两个 App 只占用 1 个设备名额。
class LicenseGate extends StatefulWidget {
  const LicenseGate({super.key, required this.child});

  final Widget child;

  @override
  State<LicenseGate> createState() => _LicenseGateState();
}

class _LicenseGateState extends State<LicenseGate> with WidgetsBindingObserver {
  final TextEditingController _controller = TextEditingController();
  bool _checking = true;
  bool _verified = false;
  bool _busy = false;
  String _error = '';
  String _lastVerifyKey = '';
  DateTime _lastSilentVerify = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_restore());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _verified &&
        DateTime.now().difference(_lastSilentVerify) > const Duration(minutes: 10)) {
      _lastSilentVerify = DateTime.now();
      unawaited(_silentVerify(_lastVerifyKey));
    }
  }

  Future<String> _deviceId(SharedPreferences prefs) async {
    try {
      if (Platform.isAndroid) {
        final id = await const MethodChannel('duanju/device')
            .invokeMethod<String>('androidId');
        final clean = (id ?? '').trim();
        if (clean.isNotEmpty) return 'and-$clean';
      }
    } catch (_) {
      // 取不到 ANDROID_ID 时退回本机生成的设备标识
    }
    var d = prefs.getString(_kLicenseDevice);
    if (d == null || d.isEmpty) {
      d = 'dev-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}-'
          '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
      await prefs.setString(_kLicenseDevice, d);
    }
    return d;
  }

  /// 调用现有授权后台的 /v1/license/activate（同一个 Server / 同一套卡密记录）。
  Future<Map<String, dynamic>> _activate(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final device = await _deviceId(prefs);
    const bases = [
      'https://658666.xyz',
      'http://103.236.97.121:8088/hg-relay',
    ];
    for (final base in bases) {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client
            .postUrl(Uri.parse('$base/v1/license/activate'))
            .timeout(const Duration(seconds: 8));
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        req.add(utf8.encode(jsonEncode({
          'key': key,
          'device': device,
          'deviceName': '真果鉴',
        })));
        final res = await req.close().timeout(const Duration(seconds: 12));
        final body = await res
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 8));
        final data = jsonDecode(body);
        if (data is Map && data['ok'] == true) {
          return Map<String, dynamic>.from(data);
        }
        if (data is Map && data['message'] != null) {
          throw LicenseAuthException(data['message'].toString());
        }
        throw LicenseAuthException('授权服务器返回异常');
      } on LicenseAuthException {
        rethrow;
      } catch (_) {
        // 换下一个地址重试
      } finally {
        client.close(force: true);
      }
    }
    throw LicenseAuthException('网络连接失败，请检查网络后重试');
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = prefs.getString(_kLicenseKey) ?? '';
      final exp = prefs.getInt(_kLicenseExpiry) ?? 0;
      if (key.isNotEmpty && exp > DateTime.now().millisecondsSinceEpoch) {
        _lastVerifyKey = key;
        _controller.text = key;
        _lastSilentVerify = DateTime.now();
        if (mounted) {
          setState(() {
            _checking = false;
            _verified = true;
          });
        }
        unawaited(_silentVerify(key));
      } else {
        _controller.text = key;
        if (mounted) setState(() => _checking = false);
      }
    } catch (_) {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _silentVerify(String key) async {
    if (key.isEmpty) return;
    try {
      final data = await _activate(key);
      await _saveOk(key, data);
      if (mounted && !_verified) setState(() => _verified = true);
    } on LicenseAuthException catch (e) {
      // 只有服务器明确表示授权无效时才退回输入页；网络失败不影响已激活用户
      if (e.message.contains('网络连接失败')) return;
      await _clear();
      if (mounted) {
        setState(() {
          _verified = false;
          _error = e.message;
        });
      }
    } catch (_) {
      // 忽略后台校验错误
    }
  }

  Future<void> _saveOk(String key, Map<String, dynamic> data) async {
    final license = data['license'];
    int expiresAt = 0;
    if (license is Map && license['expiresAt'] is num) {
      expiresAt = (license['expiresAt'] as num).toInt();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLicenseKey, key);
    await prefs.setInt(_kLicenseExpiry, expiresAt);
    _lastVerifyKey = key;
  }

  Future<void> _clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kLicenseKey);
    await prefs.remove(_kLicenseExpiry);
  }

  Future<void> _submit() async {
    if (_busy) return;
    final key = _controller.text.trim().toUpperCase();
    if (key.isEmpty) {
      setState(() => _error = '请输入授权码');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final data = await _activate(key);
      await _saveOk(key, data);
      if (mounted) {
        setState(() {
          _busy = false;
          _verified = true;
          _lastSilentVerify = DateTime.now();
        });
      }
    } on LicenseAuthException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '授权失败，请重试';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_checking) {
      return const MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          backgroundColor: Color(0xFF0F0F10),
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('HG',
                    style: TextStyle(
                        fontSize: 44,
                        fontWeight: FontWeight.bold,
                        color: Colors.white)),
                SizedBox(height: 14),
                Text('检查授权…',
                    style: TextStyle(fontSize: 14, color: Colors.white60)),
              ],
            ),
          ),
        ),
      );
    }
    if (_verified) return widget.child;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: const Color(0xFF0F0F10),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: const Color(0xFF2F9BD6),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: const Text('HG',
                        style: TextStyle(
                            fontSize: 30,
                            fontWeight: FontWeight.bold,
                            color: Colors.white)),
                  ),
                  const SizedBox(height: 30),
                  const Text('输入授权码 解锁精彩影视',
                      style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          color: Colors.white)),
                  const SizedBox(height: 10),
                  const Text('首次使用会自动绑定本设备',
                      style: TextStyle(fontSize: 14, color: Colors.white60)),
                  const SizedBox(height: 30),
                  TextField(
                    controller: _controller,
                    textAlign: TextAlign.center,
                    textCapitalization: TextCapitalization.characters,
                    inputFormatters: [LengthLimitingTextInputFormatter(24)],
                    style: const TextStyle(
                        color: Colors.white, fontSize: 17, letterSpacing: 1.2),
                    onChanged: (v) {
                      final up = v.toUpperCase();
                      if (up != v) _controller.value = _controller.value.copyWith(
                        text: up,
                        selection: TextSelection.collapsed(offset: up.length),
                      );
                    },
                    onSubmitted: (_) => _submit(),
                    decoration: InputDecoration(
                      hintText: 'LG-XXXX-XXXX',
                      hintStyle: const TextStyle(color: Colors.white30),
                      filled: true,
                      fillColor: const Color(0xFF1C1C1E),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: const BorderSide(color: Color(0xFF333336)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: const BorderSide(color: Color(0xFF2F9BD6)),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: FilledButton(
                      onPressed: _busy ? null : _submit,
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF2F9BD6),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14)),
                      ),
                      child: Text(_busy ? '验证中…' : '进入',
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w600)),
                    ),
                  ),
                  if (_error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 18),
                      child: Text(_error,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              fontSize: 14, color: Color(0xFFF87171))),
                    ),
                  const SizedBox(height: 34),
                  const Text('购买授权联系QQ 2741625118',
                      style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFF5C445))),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}