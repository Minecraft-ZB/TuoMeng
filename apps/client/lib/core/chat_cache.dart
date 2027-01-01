import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class ChatCache {
  static final _hash=RegExp(r'^[a-f0-9]{64}$');
  static String owner(String server,String account)=>sha256.convert(utf8.encode(jsonEncode([server,account]))).toString();
  static Future<Directory> root(String owner) async {
    if(!_hash.hasMatch(owner))throw const FormatException();
    return Directory(p.join((await getApplicationCacheDirectory()).path,'channel-images-v2',owner));
  }
  static Future<void> clear(String owner,{String? scope}) async{
    if(scope!=null&&!_hash.hasMatch(scope))return;
    try{
      final base=await root(owner);
      final dir=scope==null?base:Directory(p.join(base.path,scope));
      if(!await dir.exists() || await FileSystemEntity.isLink(dir.path))return;
      final dirs=<Directory>[];
      await for(final e in dir.list(recursive:true,followLinks:false)){
        if(e is File && RegExp(r'^[0-9a-f]{64}\.png(?:\.\d+\.tmp)?$').hasMatch(p.basename(e.path)))await e.delete();
        if(e is Directory)dirs.add(e);
      }
      for(final d in [...dirs.reversed,dir]) {
        if(await d.exists() && await d.list().isEmpty)await d.delete();
      }
    }on FileSystemException{return;}on UnsupportedError{return;}catch(_){
      // Test and headless clients may not have a registered cache provider.
    }
  }
}
