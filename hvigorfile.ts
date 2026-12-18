import { appTasks } from '@ohos/hvigor-ohos-plugin';
import * as fs from 'fs';
import * as path from 'path';

const xbPackage = path.resolve(process.cwd(), 'xb_components', 'oh-package.json5');
if (!fs.existsSync(xbPackage)) {
  throw new Error(
    'xb_components 子模块未检出，工程无法解析 HAR 依赖。请执行: git submodule update --init --recursive'
  );
}

export default {
    system: appTasks,  /* Built-in plugin of Hvigor. It cannot be modified. */
    plugins:[]         /* Custom plugin to extend the functionality of Hvigor. */
}
