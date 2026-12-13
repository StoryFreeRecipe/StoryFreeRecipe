import 'dart:async';
import 'perf.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path_provider/path_provider.dart';

class RecipeStore {
  static late Database db;
  static late Directory folder;
  static final saving=<String>{};
  static Future<void> init() async {
    folder=await getApplicationDocumentsDirectory();
    db=await openDatabase('${folder.path}/recipes.db',version:1,onCreate:(d,v) async {
      await d.execute('CREATE TABLE recipes (id INTEGER PRIMARY KEY, source TEXT UNIQUE NOT NULL, data TEXT NOT NULL, title TEXT NOT NULL, category TEXT NOT NULL DEFAULT \'\', notes TEXT NOT NULL DEFAULT \'\', favorite INTEGER NOT NULL DEFAULT 0, photo TEXT NOT NULL DEFAULT \'\', saved INTEGER NOT NULL)');
    });
  }
  static String key(String source) {final u=Uri.tryParse(source); return u==null?source:u.replace(fragment:'',query:'').toString().replaceFirst(RegExp(r'\?$'),'').replaceFirst(RegExp(r'/$'),'');}
  static const defaults=['Breakfast','Lunch','Dinner','Dessert'];
  static Future<String> save(Map<String,dynamic> data) async {
    final source=data['source']?.toString()??'';
    if(source.isEmpty) throw StateError('Recipe source missing');
    final k=key(source);
    if(!saving.add(k)) return 'Recipe is already being saved';
    try {
      final existing=await db.query('recipes',where:'source = ?',whereArgs:[k]);
      if(existing.isNotEmpty) {
        final row=existing.first;
        if((row['photo'] as String).isEmpty) {
          final photo=await downloadPhoto(data,row['id'] as int);
          if(photo.isNotEmpty){await update(row['id'] as int,{'photo':photo});return 'Saved recipe photo repaired';}
        }
        return 'Recipe already saved';
      }
      final id=await db.insert('recipes',{'source':k,'data':jsonEncode(data),'title':data['title']?.toString()??'Recipe','saved':DateTime.now().millisecondsSinceEpoch});
      final photo=await downloadPhoto(data,id);
      if(photo.isNotEmpty) await db.update('recipes',{'photo':photo},where:'id = ?',whereArgs:[id]);
      return photo.isEmpty?'Recipe saved offline; photo unavailable':'Recipe and photo saved offline';
    } finally {saving.remove(k);}
  }
  static Future<String> downloadPhoto(Map<String,dynamic> data,int id) async {
    final photoPerf=Stopwatch()..start();
    final base=Uri.tryParse(data['source']?.toString()??'');
    final raw=data['imageCandidates'];
    final urls=<String>{for(final v in [if(raw is List) ...raw,data['image']]) if(v is String && v.isNotEmpty) v};
    final client=HttpClient()..connectionTimeout=const Duration(seconds:5);
    try {
      for(final value in urls.take(4)) {
        try {
          final uri=base?.resolve(value); if(uri==null||uri.scheme!='https'&&uri.scheme!='http') continue;
          final req=await client.getUrl(uri).timeout(const Duration(seconds:5));
          req.headers.set('User-Agent','Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36');
          req.headers.set('Referer','${base!.scheme}://${base.authority}/');
          req.headers.set('Accept','image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8');
          final res=await req.close().timeout(const Duration(seconds:5));
          if(res.statusCode!=200||res.headers.contentType?.primaryType!='image'){await res.drain<void>().timeout(const Duration(seconds:5));continue;}
          final bytes=<int>[];
          await for(final chunk in res.timeout(const Duration(seconds:5))) {bytes.addAll(chunk);if(bytes.length>15000000) throw StateError('Image too large');}
          if(bytes.isEmpty) continue;
          final file=File('${folder.path}/recipe_$id.img'); await file.writeAsBytes(bytes,flush:true);return file.path;
        } catch(_) {continue;}
      }
      for(final value in urls.take(4)) {
        final uri=base?.resolve(value);
        if(uri==null || !['https','http'].contains(uri.scheme)) continue;
        try {
          final bytes=await browserBytes(uri,base!);
          if(bytes==null || bytes.isEmpty || bytes.length>15000000) continue;
          final file=File('${folder.path}/recipe_$id.img');
          await file.writeAsBytes(bytes,flush:true);return file.path;
        } catch(e){debugPrint('Offline photo fallback: $e');}
      }
      return '';
    } finally {client.close(force:true);perfLog("offline_photo_download_attempts",photoPerf,detail:"host=${base?.host}");}
  }
  static Future<List<int>?> browserBytes(Uri uri,Uri base) async {
    final done=Completer<List<int>?>();
    final timer=Stopwatch()..start();
    perfEvent("offline_webview_create", "host=${base.host}");
    final controller=WebViewController();
    try {
    void finish(List<int>? bytes){if(!done.isCompleted)done.complete(bytes);}
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.addJavaScriptChannel('OfflinePhoto',onMessageReceived:(m){
      try {finish(m.message.length>20000000?null:base64Decode(m.message));} catch(_){finish(null);}
    });
    await controller.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest:(r)=>r.url==uri.toString()?NavigationDecision.navigate:NavigationDecision.prevent,
      onPageFinished:(url) async {
        if(url!=uri.toString() || done.isCompleted)return;
        try {await controller.runJavaScript(r"""(async()=>{try{const i=document.images[0];if(!i)throw Error();await i.decode();const c=document.createElement('canvas');const scale=Math.min(1,1600/Math.max(i.naturalWidth,i.naturalHeight));c.width=Math.max(1,Math.round(i.naturalWidth*scale));c.height=Math.max(1,Math.round(i.naturalHeight*scale));c.getContext('2d').drawImage(i,0,0,c.width,c.height);OfflinePhoto.postMessage(c.toDataURL('image/png').split(',')[1]);}catch(e){OfflinePhoto.postMessage('!');}})();""");}catch(_){finish(null);}
      },onWebResourceError:(e){if(e.isForMainFrame==true)finish(null);}
    ));
    await controller.loadRequest(uri,headers:{'Referer':'${base.scheme}://${base.authority}/'});
    return await done.future.timeout(const Duration(seconds:10),onTimeout:()=>null);
    } finally {perfLog("offline_webview_operation_end",timer,detail:"host=${base.host}");}
  }
  static Future<void> repair(Map<String,dynamic> data) async {
    final k=key(data['source']?.toString()??'');
    if(!saving.add(k))return;
    try {
      final rows=await db.query('recipes',where:'source = ?',whereArgs:[k]);
      if(rows.isEmpty || (rows.first['photo'] as String).isNotEmpty)return;
      final id=rows.first['id'] as int;
      final photo=await downloadPhoto(data,id);
      if(photo.isNotEmpty)await update(id,{'photo':photo});
    }finally{saving.remove(k);}
  }
  static Future<List<Map<String,Object?>>> all()=>db.query('recipes',orderBy:'saved DESC');
  static Future<void> update(int id,Map<String,Object?> values) async {await db.update('recipes',values,where:'id = ?',whereArgs:[id]);}
  static Future<void> remove(Map<String,Object?> row) async {await db.delete('recipes',where:'id = ?',whereArgs:[row['id']]);final p=row['photo'] as String;if(p.isNotEmpty){try{await File(p).delete();}catch(_){}}}
}

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key,required this.openOriginal,required this.recipeBuilder});
  final ValueChanged<String> openOriginal;
  final Widget Function(Map<String,dynamic>) recipeBuilder;
  @override State<LibraryScreen> createState()=>_LibraryScreenState();
}
class _LibraryScreenState extends State<LibraryScreen> {
  List<Map<String,Object?>> rows=[];
  String query='',category='',sort='Recent'; bool favorites=false,loading=true;
  @override void initState(){super.initState();refresh();}
  Future<void> refresh() async {final timer=Stopwatch()..start();final result=await RecipeStore.all();perfLog("library_query",timer,detail:"rows=${result.length}");if(mounted){setState((){rows=result;loading=false;});perfFrame("library_refresh_frame",timer);}}
  Future<void> edit(Map<String,Object?> row) async {
    final existing=row['category'] as String;
    final options=categoryOptions;
    String selected=existing, custom='', notes=row['notes'] as String;
    final values=await showDialog<Map<String,Object?>>(context:context,builder:(c)=>StatefulBuilder(builder:(c,setDialog)=>AlertDialog(
      title:const Text('Recipe details'),content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        DropdownButtonFormField<String>(initialValue:selected, isExpanded:true,decoration:const InputDecoration(labelText:'Category'),items:[const DropdownMenuItem(value:'',child:Text('Uncategorized')),for(final name in options) DropdownMenuItem(value:name,child:Text(name)),const DropdownMenuItem(value:'\u0000custom',child:Text('Create custom category'))],onChanged:(v)=>setDialog(()=>selected=v??'')),
        if(selected=='\u0000custom') TextFormField(decoration:const InputDecoration(labelText:'New category name'),onChanged:(v)=>custom=v),
        TextFormField(initialValue:notes,maxLines:5,decoration:const InputDecoration(labelText:'Personal notes'),onChanged:(v)=>notes=v)
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('Cancel')),FilledButton(onPressed:(){final name=selected=='\u0000custom'?custom.trim():selected;if(selected=='\u0000custom'&&name.isEmpty)return;Navigator.pop(c,{'category':name,'notes':notes.trim()});},child:const Text('Save'))])));
    if(values!=null){await RecipeStore.update(row['id'] as int,values);await refresh();}
  }
  List<String> get categoryOptions {
    final extra=rows.map((r)=>r['category'] as String).where((s)=>s.isNotEmpty&&!RecipeStore.defaults.contains(s)).toSet().toList()..sort();
    return [...RecipeStore.defaults,...extra];
  }
  Future<void> manageCategories() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const CategoryManager()));
    await refresh();
    if(mounted && !categoryOptions.contains(category)) setState(()=>category='');
  }
  Future<void> delete(Map<String,Object?> row) async {final ok=await showDialog<bool>(context:context,builder:(c)=>AlertDialog(title:const Text('Delete saved recipe?'),content:Text(row['title'] as String),actions:[TextButton(onPressed:()=>Navigator.pop(c,false),child:const Text('Cancel')),FilledButton(onPressed:()=>Navigator.pop(c,true),child:const Text('Delete'))]));if(ok==true){await RecipeStore.remove(row);await refresh();}}
  void view(Map<String,Object?> row){final timer=Stopwatch()..start();final data=Map<String,dynamic>.from(jsonDecode(row['data'] as String) as Map);data['_offline']=true;data['_photo']=row['photo'];Navigator.push(context,MaterialPageRoute(builder:(c)=>Scaffold(appBar:AppBar(title:const Text('Saved recipe'),actions:[TextButton(onPressed:()=>widget.openOriginal(data['source'].toString()),child:const Text('View Original'))]),body:Column(children:[if((row['notes'] as String).isNotEmpty) Padding(padding:const EdgeInsets.all(12),child:Text('Notes: ${row['notes']}')),Expanded(child:widget.recipeBuilder(data))]))));perfFrame("offline_recipe_first_frame",timer);}
  @override Widget build(BuildContext context){
    final filterPerf=Stopwatch()..start();
    final categories=categoryOptions;
    final q=query.toLowerCase().trim();
    final filtered=rows.where((r){final d=jsonDecode(r['data'] as String) as Map;return (!favorites||r['favorite']==1)&&(!categories.contains(category)||r['category']==category)&&('${r['title']} ${(d['ingredients'] as List).join(' ')}'.toLowerCase().contains(q));}).toList();
    if(sort=='Title') filtered.sort((a,b)=>(a['title'] as String).toLowerCase().compareTo((b['title'] as String).toLowerCase()));
    if(sort=='Oldest') filtered.sort((a,b)=>(a['saved'] as int).compareTo(b['saved'] as int));
    perfLog('library_filter_sort',filterPerf,detail:'rows=${rows.length} matches=${filtered.length}');
    return Scaffold(appBar:AppBar(title:const Text('My Recipes'),actions:[IconButton(tooltip:'Manage Categories',onPressed:manageCategories,icon:const Icon(Icons.folder_open))]),body:SafeArea(child:Column(children:[
      Padding(padding:const EdgeInsets.all(12),child:TextField(onChanged:(v)=>setState(()=>query=v),decoration:InputDecoration(prefixIcon:const Icon(Icons.search),hintText:'Search recipes or ingredients',border:OutlineInputBorder(borderRadius:BorderRadius.circular(28))))),
      Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:Wrap(spacing:8,runSpacing:4,children:[FilterChip(label:const Text('Favorites'),selected:favorites,onSelected:(v)=>setState(()=>favorites=v)),DropdownButton<String>(value:categories.contains(category)?category:'',items:[const DropdownMenuItem(value:'',child:Text('All categories')),for(final c in categories) DropdownMenuItem(value:c,child:Text(c))],onChanged:(v)=>setState(()=>category=v??'')),DropdownButton<String>(value:sort,items:[for(final s in ['Recent','Oldest','Title']) DropdownMenuItem(value:s,child:Text(s))],onChanged:(v)=>setState(()=>sort=v??'Recent'))])),
      Padding(padding:const EdgeInsets.symmetric(horizontal:12,vertical:4),child:SizedBox(width:double.infinity,child:OutlinedButton.icon(onPressed:loading?null:manageCategories,icon:const Icon(Icons.folder_open),label:const Text('Manage Categories')))),
      Padding(padding:const EdgeInsets.all(8),child:Text(filtered.length==rows.length?'${rows.length} saved ${rows.length==1?'recipe':'recipes'}':'${filtered.length} of ${rows.length} saved recipes')),
      Expanded(child:loading?const Center(child:CircularProgressIndicator()):filtered.isEmpty?const Center(child:Text('No recipes found')):ListView.separated(itemCount:filtered.length,separatorBuilder:(_,i)=>const Divider(height:1),itemBuilder:(c,i){final r=filtered[i];final photo=r['photo'] as String;return ListTile(onTap:()=>view(r),leading:photo.isEmpty?const SizedBox(width:76,child:Icon(Icons.restaurant_menu)):ClipRRect(borderRadius:BorderRadius.circular(8),child:Image.file(File(photo),width:76,height:76,cacheWidth:(76 * MediaQuery.devicePixelRatioOf(c)).ceil(),fit:BoxFit.cover,errorBuilder:(_,__,___)=>const SizedBox(width:76,child:Icon(Icons.restaurant_menu)))),title:Text(r['title'] as String),subtitle:Row(children:[Flexible(child:Text(r['category']==''?'Uncategorized':r['category'] as String)),const SizedBox(width:6),const Tooltip(message:'Recipe available offline',child:Icon(Icons.offline_pin,size:16)),const SizedBox(width:4),Tooltip(message:photo.isEmpty?'Photo unavailable offline':'Photo saved offline',child:Icon(photo.isEmpty?Icons.hide_image_outlined:Icons.image_outlined,size:16))]),trailing:Row(mainAxisSize:MainAxisSize.min,children:[IconButton(tooltip:'Favorite',icon:Icon(r['favorite']==1?Icons.favorite:Icons.favorite_border),onPressed:() async {await RecipeStore.update(r['id'] as int,{'favorite':r['favorite']==1?0:1});await refresh();}),PopupMenuButton<String>(onSelected:(v){if(v=='edit')edit(r);else delete(r);},itemBuilder:(_)=>[const PopupMenuItem(value:'edit',child:Text('Category & notes')),const PopupMenuItem(value:'delete',child:Text('Delete'))]) ]));})),
    ])));
  }
}

class CategoryManager extends StatefulWidget {
  const CategoryManager({super.key});
  @override State<CategoryManager> createState()=>_CategoryManagerState();
}
class _CategoryManagerState extends State<CategoryManager> {
  List<String> names=[];
  bool busy=false;
  @override void initState(){super.initState();load();}
  Future<void> load() async {
    final rows=await RecipeStore.all();
    final result=rows.map((r)=>r['category'] as String).where((n)=>n.isNotEmpty&&!RecipeStore.defaults.contains(n)).toSet().toList()..sort();
    if(mounted)setState(()=>names=result);
  }
  Future<void> change(String name,bool remove) async {
    String next=name;
    final result=await showDialog<String>(context:context,builder:(c)=>AlertDialog(
      title:Text(remove?'Delete category?':'Rename category'),
      content:remove?Text('Recipes in $name will become Uncategorized. No recipes will be deleted.'):TextFormField(initialValue:name,autofocus:true,onChanged:(v)=>next=v,decoration:const InputDecoration(labelText:'Category name')),
      actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('Cancel')),FilledButton(onPressed:(){if(remove||next.trim().isNotEmpty)Navigator.pop(c,remove?'':next.trim());},child:Text(remove?'Delete':'Rename'))]));
    if(result==null||!mounted)return;
    if(!remove && [...RecipeStore.defaults,...names.where((n)=>n!=name)].any((n)=>n.toLowerCase()==result.toLowerCase())){
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Category already exists')));return;
    }
    setState(()=>busy=true);
    try {await RecipeStore.db.update('recipes',{'category':result},where:'category = ?',whereArgs:[name]);await load();}
    catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('Could not update category: $e')));}
    finally{if(mounted)setState(()=>busy=false);}
  }
  @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('Manage Categories')),body:ListView(children:[
    const ListTile(title:Text('Default categories')),
    for(final name in RecipeStore.defaults) ListTile(title:Text(name),trailing:const Icon(Icons.lock_outline)),
    const Divider(),const ListTile(title:Text('Custom categories')),
    if(names.isEmpty)const ListTile(title:Text('No custom categories')),
    for(final name in names)ListTile(title:Text(name),trailing:Row(mainAxisSize:MainAxisSize.min,children:[IconButton(tooltip:'Rename',onPressed:busy?null:()=>change(name,false),icon:const Icon(Icons.edit_outlined)),IconButton(tooltip:'Delete',onPressed:busy?null:()=>change(name,true),icon:const Icon(Icons.delete_outline))]))
  ]));
}
