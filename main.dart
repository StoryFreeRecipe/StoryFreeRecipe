import 'dart:convert';
import 'dart:io';
import 'library.dart';
import 'perf.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  final startup=Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  // Bound the decoded image cache; original offline files are unchanged.
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
  PaintingBinding.instance.imageCache.maximumSize = 100;
  final phase=Stopwatch()..start();
  final prefs = await SharedPreferences.getInstance();
  perfLog("preferences",phase); phase.reset();
  await RecipeStore.init();
  perfLog("database_init",phase); phase.reset();
  final engine = await rootBundle.loadString('assets/extractor.js');
  perfLog("engine_init",phase);
  WidgetsBinding.instance.addTimingsCallback((frames) {
    for (final frame in frames) {
      if (frame.buildDuration.inMicroseconds > 16667 || frame.rasterDuration.inMicroseconds > 16667) {
        perfEvent('slow_frame', 'build_ms=${frame.buildDuration.inMicroseconds / 1000} raster_ms=${frame.rasterDuration.inMicroseconds / 1000}');
      }
    }
  });
  runApp(RecipeApp(prefs: prefs, engine: engine));
  perfFrame("startup_first_frame",startup);
}
class RecipeApp extends StatefulWidget {
  const RecipeApp({super.key, required this.prefs, required this.engine});
  final SharedPreferences prefs;
  final String engine;
  @override State<RecipeApp> createState() => _RecipeAppState();
}
class _RecipeAppState extends State<RecipeApp> {
  late bool dark = widget.prefs.getBool('dark') ?? false;
  @override Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false, title: 'Story Free Recipe',
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.grey, brightness: Brightness.light, dynamicSchemeVariant: DynamicSchemeVariant.monochrome), scaffoldBackgroundColor: Colors.white, useMaterial3: true),
    darkTheme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.grey, brightness: Brightness.dark, dynamicSchemeVariant: DynamicSchemeVariant.monochrome), scaffoldBackgroundColor: const Color(0xFF121212), useMaterial3: true),
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    home: Browser(engine: widget.engine, dark: dark, toggle: () {setState(() => dark = !dark); widget.prefs.setBool('dark', dark);}),
  );
}
class Browser extends StatefulWidget {
  const Browser({super.key, required this.engine, required this.dark, required this.toggle});
  final String engine; final bool dark; final VoidCallback toggle;
  @override State<Browser> createState() => _BrowserState();
}
class _BrowserState extends State<Browser> {
  static const shareChannel=MethodChannel('com.storyfreerecipe/share');
  String? sharedUrl(String text) {
    final match=RegExp(r'https?://[^\s<>" ]+',caseSensitive:false).firstMatch(text);
    final value=match?.group(0)?.replaceFirst(RegExp(r'[.,;!)]+$'),'');
    final uri=Uri.tryParse(value??'');
    return uri!=null && uri.host.isNotEmpty?value:null;
  }
  Future<void> receiveShare() async {
    try {
      final text=await shareChannel.invokeMethod<String>('takeShare');
      if(!mounted||text==null)return;
      final url=sharedUrl(text);
      if(url==null){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('No valid recipe link found')));return;}
      Navigator.of(context).popUntil((r)=>r.isFirst);
      await open(url);
    } on PlatformException catch(e){debugPrint('Share: $e');} on MissingPluginException { }
  }
  final address = TextEditingController();
  final addressFocus = FocusNode();
  String currentUrl = '';
  bool selectOnTap = true;
  void addressChanged() {if(mounted) setState(() {});}
  void focusChanged() {
    if (!addressFocus.hasFocus) {
      selectOnTap = true;
      if (!home) {address.value=TextEditingValue(text:currentUrl,selection:const TextSelection.collapsed(offset:0));}
    }
  }
  late final WebViewController web;
  bool home = true, loading = false, original = false, scanning = false;
  int generation = 0;
  Stopwatch? navigationPerf;
  Stopwatch? pagePerf;
  Map<String,dynamic>? recipe;
  String status = '';
  @override void initState() {
    super.initState();
    shareChannel.setMethodCallHandler((call) async {if(call.method=='shareReady')await receiveShare();});
    WidgetsBinding.instance.addPostFrameCallback((_) {if(mounted)receiveShare();});
    address.addListener(addressChanged);
    addressFocus.addListener(focusChanged);
    web = WebViewController()..setJavaScriptMode(JavaScriptMode.unrestricted)..setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (r) {final u = Uri.tryParse(r.url); return u != null && ['https','http'].contains(u.scheme) ? NavigationDecision.navigate : NavigationDecision.prevent;},
      onPageStarted: (url) {if (!mounted) return; generation++; perfEvent("page_start", "nav=$generation host=${perfHost(url)}"); navigationPerf ??= Stopwatch()..start(); pagePerf=Stopwatch()..start(); setState(() {currentUrl=url; if(!addressFocus.hasFocus) address.value=TextEditingValue(text:url,selection:const TextSelection.collapsed(offset:0)); loading=true; recipe=null; original=false; status=''; scanning=false;});},
      onPageFinished: (url) async {if (!mounted) return; if(pagePerf!=null) perfLog("page_started_to_finished",pagePerf!,detail:"nav=$generation host=${perfHost(url)}"); setState(() => loading=false); await scan();},
      onWebResourceError: (e) {if (mounted && e.isForMainFrame == true) setState(() {loading=false; status='Page could not load: ${e.description}';});},
    ));
  }
  @override void dispose() {shareChannel.setMethodCallHandler(null); address.removeListener(addressChanged); addressFocus.removeListener(focusChanged); addressFocus.dispose(); address.dispose(); super.dispose();}
  Future<void> open(String value) async {
    final q=value.trim(); if(q.isEmpty) return;
    Uri? u=Uri.tryParse(q);
    if(u != null && !u.hasScheme && !q.contains(' ') && q.contains('.')) u=Uri.tryParse('https://$q');
    if(u==null || !['http','https'].contains(u.scheme) || u.host.isEmpty) u=Uri.https('www.google.com','/search',{'q':q});
    FocusScope.of(context).unfocus();
    setState(() {home=false; recipe=null; original=false; loading=true; status='';});
    navigationPerf=Stopwatch()..start();
    await web.loadRequest(u);
  }
  Future<void> scan() async {
    if(scanning || home) return;
    final token=generation;
    final scanPerf=Stopwatch()..start();
    final detail="nav=$token host=${perfHost(currentUrl)}";
    setState(() {scanning=true; status='';});
    try {
      for(final delay in [0, 900, 1800]) {
        if(delay>0) await Future<void>.delayed(Duration(milliseconds:delay));
        if(!mounted || token!=generation || home) return;
        final jsPerf=Stopwatch()..start();
        final raw=await web.runJavaScriptReturningResult(widget.engine);
        perfLog("extract_js",jsPerf,detail:detail);
        dynamic data=raw;
        for(int i=0;i<2 && data is String;i++) {data=jsonDecode(data);}
        if(!mounted || token!=generation || home) return;
        if(data is Map && data['ingredients'] is List && data['instructions'] is List) {
          setState(() {recipe=Map<String,dynamic>.from(data);}); perfLog("extract_total",scanPerf,detail:detail); perfFrame("recipe_first_frame",Stopwatch()..start(),detail:detail); if(navigationPerf!=null){perfFrame("navigation_to_recipe_frame",navigationPerf!,detail:detail);navigationPerf=null;} RecipeStore.repair(Map<String,dynamic>.from(data)).catchError((Object e){debugPrint('Photo repair: $e');}); return;
        }
      }
      if(mounted && token==generation) setState(() => status='No complete recipe detected. Browse or try Extract again.');
    } catch (_) {if(mounted && token==generation) setState(() => status='Extraction unavailable. Try Extract again.');}
    finally {if(mounted && token==generation) setState(() => scanning=false);}
  }
  void goHome() {navigationPerf=null;generation++; setState(() {home=true; recipe=null; original=false; loading=false; scanning=false; status=''; currentUrl=''; address.clear();});}
  Future<void> back() async {if(recipe!=null && !original) {setState(() => original=true); return;} if(await web.canGoBack()) {await web.goBack();} else {goHome();}}
  @override Widget build(BuildContext context) {
    return PopScope(canPop: home, onPopInvokedWithResult: (didPop, result) {if(!didPop) back();}, child: Scaffold(
      appBar: AppBar(title: const Text('story free recipe.'), actions:[IconButton(tooltip:'My Recipes',onPressed:(){addressFocus.unfocus(); Navigator.of(context).push(MaterialPageRoute(builder:(_)=>LibraryScreen(openOriginal:(url){Navigator.of(context).popUntil((r)=>r.isFirst);open(url);},recipeBuilder:(data)=>RecipeView(data:data))));},icon:const Icon(Icons.book_outlined)),IconButton(tooltip:'Toggle theme',onPressed:widget.toggle,icon:Icon(widget.dark?Icons.light_mode:Icons.dark_mode))]),
      body: SafeArea(child: home ? Center(child: SingleChildScrollView(padding:const EdgeInsets.all(24), child: Column(mainAxisSize:MainAxisSize.min, children:[Image.asset('assets/brand.png',width:160,color:widget.dark?Colors.white:Colors.black),const SizedBox(height:20),Text('Less story. More cooking.',style:Theme.of(context).textTheme.headlineSmall),const SizedBox(height:24),search(),const SizedBox(height:12),FilledButton(onPressed:()=>open(address.text),child:const Text('Search Google'))]))) : Column(children:[
        Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:search()),
        Row(children:[IconButton(tooltip:'Home',onPressed:goHome,icon:const Icon(Icons.home_outlined)),IconButton(tooltip:'Back',onPressed:back,icon:const Icon(Icons.arrow_back)),IconButton(tooltip:'Forward',onPressed:() async {if(await web.canGoForward()) await web.goForward();},icon:const Icon(Icons.arrow_forward)),IconButton(tooltip:'Reload',onPressed:()=>web.reload(),icon:const Icon(Icons.refresh)),const Spacer(),TextButton(onPressed:scanning?null:recipe!=null?()=>setState(()=>original=!original):scan,child:Text(recipe!=null?(original?'Recipe':'View Original'):(scanning?'Reading…':'Extract')))]),
        if(loading) const LinearProgressIndicator(),
        if(status.isNotEmpty && recipe==null) Padding(padding:const EdgeInsets.all(8),child:Text(status,style:Theme.of(context).textTheme.bodySmall)),
        Expanded(child:Stack(children:[Positioned.fill(child:WebViewWidget(controller:web)),if(recipe!=null && !original) Positioned.fill(child:Material(color:Theme.of(context).scaffoldBackgroundColor,child:RecipeView(key:ValueKey(recipe!['source']),data:recipe!,onSave:()=>saveRecipe(Map<String,dynamic>.from(recipe!)))))])),
      ])),
    ));
  }
  Future<void> saveRecipe(Map<String,dynamic> data) async {
    final savePerf=Stopwatch()..start();
    try {
      final result=await RecipeStore.save(data);
      perfLog("save_result",savePerf, detail:"host=${perfHost(data['source'])} $result");
      if(!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(result)));
    } catch(e) {if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('Could not save recipe: $e')));}
  }
  Widget search()=>TextField(controller:address, focusNode:addressFocus,
    keyboardType:TextInputType.url, textInputAction:TextInputAction.search,
    onTap:(){if(selectOnTap){selectOnTap=false; address.selection=TextSelection(baseOffset:0,extentOffset:address.text.length);}},
    onTapOutside: (_) => addressFocus.unfocus(),
    onSubmitted:open,
    decoration:InputDecoration(hintText:'Search recipes or enter URL',border:OutlineInputBorder(borderRadius:BorderRadius.circular(28)),prefixIcon:const Icon(Icons.search),suffixIcon:Row(mainAxisSize:MainAxisSize.min,children:[
      if(address.text.isNotEmpty) IconButton(tooltip:'Clear search',onPressed:(){addressFocus.requestFocus();selectOnTap=false;address.clear();},icon:const Icon(Icons.close)),
      if(address.text.isEmpty) IconButton(tooltip:'Paste link',onPressed:() async {final clip=await Clipboard.getData(Clipboard.kTextPlain);if(!mounted)return;final url=sharedUrl(clip?.text??'');if(url!=null){addressFocus.requestFocus();address.text=url;selectOnTap=false;}else{ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('No valid link on clipboard')));}},icon:const Icon(Icons.content_paste)),
      IconButton(tooltip:'Go',onPressed:()=>open(address.text),icon:const Icon(Icons.arrow_forward))])));
}
class RecipeView extends StatefulWidget {
  const RecipeView({super.key,required this.data,this.onSave}); final Map<String,dynamic> data; final VoidCallback? onSave;
  @override State<RecipeView> createState()=>_RecipeViewState();
}
class _RecipeViewState extends State<RecipeView> {
  final checked=<int>{};
  int builds=0;
  final photoPerf=Stopwatch()..start();
  bool photoLogged=false;
  String val(String k)=>widget.data[k]?.toString()??'';
  String duration(String value) {
    final m=RegExp(r'^P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:[.,]\d+)?)S)?)?$',caseSensitive:false).firstMatch(value);
    if(m==null) return value;
    final parts=<String>[];
    final units=['yr','mo','wk','day','hr','min','sec'];
    for(var i=1;i<=7;i++){final n=double.tryParse((m.group(i)??'0').replaceAll(',','.'))??0;if(n>0) parts.add('${n==n.roundToDouble()?n.toInt():n} ${units[i-1]}');}
    return parts.isEmpty?'0 min':parts.join(' ');
  }
  String metadata(String key) {
    var value=val(key).trim().replaceFirst(RegExp(r'^(?:total time|prep time|cook time|time|servings|yield)\s*:\s*',caseSensitive:false),'');
    if(key!='yield') value=duration(value);
    if(value==value.toUpperCase() && RegExp(r'[A-Z]').hasMatch(value)) value=value.toLowerCase();
    return value;
  }
  String fractions(String value) {
    const symbols={'1/2':'½','1/3':'⅓','2/3':'⅔','1/4':'¼','3/4':'¾','1/8':'⅛','3/8':'⅜','5/8':'⅝','7/8':'⅞','1/5':'⅕','2/5':'⅖','3/5':'⅗','4/5':'⅘','1/6':'⅙','5/6':'⅚'};
    return value.replaceAllMapped(RegExp(r'(?<![\d/])(\d+)[ ]+(\d+/\d+)(?![\d/])|(?<![\d/])(\d+/\d+)(?![\d/])'),(m){final f=m.group(2)??m.group(3)!;final symbol=symbols[f];return symbol==null?m.group(0)!:'${m.group(1)??''}$symbol';});
  }
  @override Widget build(BuildContext context) {
    perfEvent('recipe_build', 'host=${perfHost(widget.data['source'])} count=${++builds}');
    final ingredients=widget.data['ingredients'] as List;
    final steps=widget.data['instructions'] as List;

    int n=0;
    return ListView(padding:const EdgeInsets.all(20),children:[
      Text(val('title'),style:Theme.of(context).textTheme.headlineMedium),if(widget.onSave!=null) Align(alignment:Alignment.centerRight,child:FilledButton.icon(onPressed:widget.onSave,icon:const Icon(Icons.bookmark_add_outlined),label:const Text('Save Recipe'))),const SizedBox(height:12),
      if(widget.data.containsKey('_offline')) ...[if(val('_photo').isNotEmpty) ClipRRect(borderRadius:BorderRadius.circular(16),child:Image.file(File(val('_photo')),height:220,fit:BoxFit.cover,frameBuilder:(c,child,frame,sync){if((frame!=null||sync)&&!photoLogged){photoLogged=true;perfFrame('offline_photo_frame',photoPerf);}return child;},errorBuilder:(_,__,___)=>const Text('Photo unavailable offline'))) else const Text('Photo unavailable offline')] else RecipePhoto(data: widget.data),
      const SizedBox(height:12),
      Wrap(spacing:20,runSpacing:10,children:[for(final entry in {'Prep':'prepTime','Cook':'cookTime','Total':'totalTime','Yield':'yield'}.entries) if(val(entry.value).isNotEmpty) Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[Text(entry.key,style:Theme.of(context).textTheme.labelMedium),Text(metadata(entry.value),style:Theme.of(context).textTheme.titleSmall)])]),
      const Divider(height:24),
      Text('Ingredients',style:Theme.of(context).textTheme.titleLarge),
      for(int i=0;i<ingredients.length;i++) CheckboxListTile(dense:true,visualDensity:VisualDensity.compact,contentPadding:EdgeInsets.zero,controlAffinity:ListTileControlAffinity.leading,value:checked.contains(i),onChanged:(v)=>setState(()=>v==true?checked.add(i):checked.remove(i)),title:Text(fractions(ingredients[i].toString()),style:TextStyle(fontSize:16,decoration:checked.contains(i)?TextDecoration.lineThrough:null))),
      const Divider(),Text('Instructions',style:Theme.of(context).textTheme.titleLarge),
      for(final step in steps) Padding(padding:const EdgeInsets.symmetric(vertical:8),child:step is Map?Text('${step['heading']??''}',style:Theme.of(context).textTheme.titleMedium):Text('${++n}. $step',style:const TextStyle(height:1.5,fontSize:16))),
      const Divider(),Text('Source: ${val('source')}',style:Theme.of(context).textTheme.bodySmall),
    ]);
  }
}

class RecipePhoto extends StatefulWidget {
  const RecipePhoto({super.key, required this.data});
  final Map<String,dynamic> data;
  @override State<RecipePhoto> createState()=>_RecipePhotoState();
}
class _RecipePhotoState extends State<RecipePhoto> {
  int index=0;
  final photoPerf=Stopwatch()..start();
  bool photoLogged=false;
  bool retry=false, browser=false, queued=false;
  bool browserTried=false, nativeTried=false;
  @override void initState() {
    super.initState();
    final host=Uri.tryParse(widget.data['source']?.toString()??'')?.host.toLowerCase()??'';
    browser=host=='foodnetwork.com'||host.endsWith('.foodnetwork.com');
    browserTried=browser;
  }
  List<String> get urls {
    final source=Uri.tryParse(widget.data['source']?.toString()??'');
    final raw=widget.data['imageCandidates'];
    final result=<String>{};
    for(final v in [if(raw is List) ...raw, widget.data['image']]) {
      if(v is! String || v.trim().isEmpty) continue;
      final u=source?.resolve(v);
      if(u!=null && ['http','https'].contains(u.scheme) && u.host.isNotEmpty) result.add(u.toString());
    }
    return result.toList();
  }
  Widget placeholder({bool failed=false}) => SizedBox(height:220,width:double.infinity,child:ColoredBox(color:Theme.of(context).colorScheme.surfaceContainerHighest,child:Center(child:failed ? const Text('Photo unavailable') : const Text('Loading photo…'))));
  void advance() {
    if(queued) return;
    queued=true;
    WidgetsBinding.instance.addPostFrameCallback((_){
      if(!mounted) return;
      setState(() {
        queued=false;
        if(browser) {
          index++;
          if(index>=urls.length && browserTried && !nativeTried) {
            browser=false; index=0; retry=false;
          }
        }
        else if(!retry) {retry=true;}
        else {
          index++; retry=false;
          if(index>=urls.length){
            nativeTried=true;
            if(!browserTried){browser=true;browserTried=true;index=0;}
          }
        }
      });
    });
  }
  @override Widget build(BuildContext context) {
    final candidates=urls;
    if(candidates.isEmpty) return const SizedBox.shrink();
    if(index>=candidates.length) return ClipRRect(borderRadius:BorderRadius.circular(16),child:placeholder(failed:true));
    final url=candidates[index];
    final source=Uri.tryParse(widget.data['source']?.toString()??'');
    if(browser) return _BrowserPhoto(key:ValueKey(url),url:url,source:source,onFailure:advance,onLoaded:(){if(!photoLogged){photoLogged=true;perfFrame("online_photo_webview_ready",photoPerf,detail:"host=${perfHost(widget.data['source'])}");}});
    return ClipRRect(borderRadius:BorderRadius.circular(16),child:SizedBox(height:220,width:double.infinity,child:Image.network(url,key:ValueKey('$index-$retry'),height:220,fit:BoxFit.cover,headers:retry && source!=null ? {'Referer': '${source.scheme}://${source.authority}/','User-Agent':'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36','Accept':'image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8'} : null,frameBuilder:(c,child,frame,sync){if((frame!=null||sync)&&!photoLogged){photoLogged=true;perfFrame('online_photo_native_frame',photoPerf,detail:'host=${perfHost(widget.data['source'])}');}return (frame!=null||sync)?child:placeholder();},errorBuilder:(context,error,stack){
      if(!queued) perfLog("native_photo_failure",photoPerf,detail:"host=${perfHost(widget.data['source'])} candidate=$index retry=$retry");
      if(!queued) debugPrint('Recipe photo native failure: ${Uri.tryParse(url)?.host} candidate $index retry=$retry: $error');
      advance();
      return placeholder();
    })));
  }
}
class _BrowserPhoto extends StatefulWidget {
  const _BrowserPhoto({super.key,required this.url,required this.source,required this.onFailure,required this.onLoaded});
  final String url;
  final Uri? source;
  final VoidCallback onFailure;
  final VoidCallback onLoaded;
  @override State<_BrowserPhoto> createState()=>_BrowserPhotoState();
}
class _BrowserPhotoState extends State<_BrowserPhoto> {
  late final WebViewController controller;
  bool settled=false, ready=false;
  final lifetime=Stopwatch()..start();
  @override void dispose(){perfLog('photo_webview_widget_dispose',lifetime,detail:'host=${widget.source?.host}');super.dispose();}
  void fail(String reason) {
    if(!mounted || settled) return;
    settled=true;
    debugPrint('Recipe photo WebView failure: $reason');
    widget.onFailure();
  }
  @override void initState(){
    super.initState();
    controller=WebViewController();
    perfEvent("photo_webview_create", "host=${widget.source?.host}");
    start();
  }
  Future<void> start() async {
    try {
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.setBackgroundColor(Colors.transparent);
      await controller.addJavaScriptChannel('PhotoStatus',onMessageReceived:(m){
        if(!mounted || settled) return;
        if(m.message=='loaded'){settled=true;perfLog('photo_webview_loaded',lifetime,detail:'host=${widget.source?.host}');debugPrint('Recipe photo WebView loaded: ${Uri.tryParse(widget.url)?.host}');setState(()=>ready=true);widget.onLoaded();}
        else {fail('Image element reported failure');}
      });
      await controller.setNavigationDelegate(NavigationDelegate(onNavigationRequest:(r)=>r.url=='about:blank'||r.url==widget.source?.toString()?NavigationDecision.navigate:NavigationDecision.prevent,onWebResourceError:(e){debugPrint('Photo WebView resource error: ${e.errorCode} ${e.description}');}));
      final escaped=const HtmlEscape(HtmlEscapeMode.attribute).convert(widget.url);
      await controller.loadHtmlString('''<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="referrer" content="strict-origin-when-cross-origin"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: http:; style-src 'unsafe-inline'; script-src 'unsafe-inline'"><style>html,body{margin:0;width:100%;height:100%;overflow:hidden}img{width:100%;height:100%;object-fit:cover}</style></head><body><img src="$escaped" onload="PhotoStatus.postMessage('loaded')" onerror="PhotoStatus.postMessage('failed')"></body></html>''',baseUrl:widget.source?.toString());
      await Future<void>.delayed(const Duration(seconds:12));
      fail('Timed out');
    } catch(e){fail(e.toString());}
  }
  @override Widget build(BuildContext context)=>ClipRRect(borderRadius:BorderRadius.circular(16),child:SizedBox(height:220,child:Stack(children:[Positioned.fill(child:WebViewWidget(controller:controller)),if(!ready) Positioned.fill(child:ColoredBox(color:Theme.of(context).colorScheme.surfaceContainerHighest,child:const Center(child:Text('Loading photo…'))))])));
}
