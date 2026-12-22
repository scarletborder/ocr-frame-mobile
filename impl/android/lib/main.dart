import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'src/app/root.dart';
import 'src/core/background_queue.dart';
import 'src/core/engine_service.dart';
import 'src/core/external_accounts/external_account_store.dart';
import 'src/core/model_stages.dart';
import 'src/core/model_store.dart';
import 'src/core/project_library.dart';
import 'src/core/projects.dart';
import 'src/core/quick_translate_bridge.dart';
import 'src/core/quick_translate_pipeline.dart';
import 'src/ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final store = ModelStore.instance;
  await store.load();
  await ExternalAccountStore.instance.load();
  try {
    await EngineService.instance.start();
  } catch (error) {
    // 原生库缺失时（例如尚未链接 shard 的 iOS Flutter 外壳）保留纯 UI，
    // 引擎相关页面会显示可读的「模型不可用」提示。
    // ignore: avoid_print
    print('引擎启动失败：$error');
  }
  final documents = await getApplicationDocumentsDirectory();
  final library = ProjectLibrary(ProjectDisk.applicationStorage(documents), store);
  final stages = ModelStageDirector(store);
  final background = BackgroundQueue()..register();
  final quickTranslate = QuickTranslatePipeline(
    store: store,
    stages: stages,
    library: library,
  );
  quickTranslate.start();
  await QuickTranslateBridge.syncConfig(store);

  runApp(VlocrApp(
    store: store,
    stages: stages,
    library: library,
    background: background,
  ));
}

class VlocrApp extends StatelessWidget {
  const VlocrApp({
    super.key,
    required this.store,
    required this.stages,
    required this.library,
    required this.background,
  });

  final ModelStore store;
  final ModelStageDirector stages;
  final ProjectLibrary library;
  final BackgroundQueue background;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VLOCR',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      darkTheme: buildDarkAppTheme(),
      home: RootPage(
        store: store,
        stages: stages,
        library: library,
        background: background,
      ),
    );
  }
}
