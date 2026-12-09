/**
 * ThemeProfile.ets — AMCL 主题档案（US-I / T089）。
 *
 * 承载「四色主题 + 明暗模式」的持久化与广播：
 *  - 持久化：filesDir/ayakaleaf/settings.json 的 theme 组（{color:'sky', mode:'auto'}），
 *    经 AyakaleafSettingsStore 原子写入，重启后保持；
 *  - 广播：保存后把编码后的 ThemeSelection 写入 AppStorage
 *    （THEME_PROFILE_APPSTORAGE_KEY），页面无需各自读文件即可取当前主题。
 *
 * 与旧通道的关系：entry 此前经 PreferenceManager 的 themeSelectionV1 键持久化主题，
 * 新链路改由本模块持有 settings.json theme 组（T090 全局接入后旧通道不再被消费）。
 * 本模块是主题档案的唯一业务写入方。
 */
import { common } from '@kit.AbilityKit';
import {
  ThemeAccent, ThemeMode, ThemeSelection,
  encodeThemeSelection, decodeThemeSelection, normalizeThemeAccent
} from 'commons';
import { AyakaleafSettingsData, AyakaleafSettingsStore } from '../service/AyakaleafSettings';

/** AppStorage 广播键：值为 encodeThemeSelection 输出的 JSON 字符串。 */
export const THEME_PROFILE_APPSTORAGE_KEY: string = 'ayakaleafThemeProfile';

/** settings.json theme.mode 线格式（与 AyakaleafSettings.themeModeLine 白名单一致）。 */
const MODE_AUTO: string = 'auto';
const MODE_LIGHT: string = 'light';
const MODE_DARK: string = 'dark';

/** 主题档案：四色（color）+ 明暗（mode），AUTO 语义对应 ThemeMode.SYSTEM。 */
export class ThemeProfile {
  color: ThemeAccent;
  mode: ThemeMode;

  constructor(color: ThemeAccent = ThemeAccent.SKY, mode: ThemeMode = ThemeMode.SYSTEM) {
    this.color = color;
    this.mode = mode;
  }

  /** 转成全局主题事务通货（commons ThemeSelection）。 */
  toSelection(): ThemeSelection {
    return new ThemeSelection(this.mode, this.color);
  }

  /** 从主题事务通货构建档案；未知色值经 normalize 回退天空蓝。 */
  static fromSelection(selection: ThemeSelection): ThemeProfile {
    return new ThemeProfile(normalizeThemeAccent(selection.accent), selection.mode);
  }
}

/** settings.json theme.mode 线格式 → ThemeMode；未知值跟随系统。 */
function decodeModeLine(value: string): ThemeMode {
  if (value === MODE_LIGHT) return ThemeMode.LIGHT;
  if (value === MODE_DARK) return ThemeMode.DARK;
  return ThemeMode.SYSTEM;
}

/** ThemeMode → settings.json theme.mode 线格式。 */
function encodeModeLine(mode: ThemeMode): string {
  if (mode === ThemeMode.LIGHT) return MODE_LIGHT;
  if (mode === ThemeMode.DARK) return MODE_DARK;
  return MODE_AUTO;
}

/** 把确认后的主题选择广播到 AppStorage，供页面免读文件取值。 */
export function broadcastThemeSelection(selection: ThemeSelection): void {
  AppStorage.setOrCreate<string>(THEME_PROFILE_APPSTORAGE_KEY, encodeThemeSelection(selection));
}

/**
 * 主题档案存取：settings.json theme 组的唯一业务读写口。
 *
 * 与旧 PreferenceManager 通道不同，这里同步读写本地文件（AtomicFileWriter 原子
 * 替换），没有 pending 队列——主题选择是纯本地偏好，不存在多端竞争写。
 */
export class ThemeProfileStore {
  private readonly store_: AyakaleafSettingsStore;

  constructor(context: common.Context) {
    this.store_ = new AyakaleafSettingsStore(context);
  }

  /** 读取档案；文件缺失/损坏时由 AyakaleafSettingsStore 兜底为 sky/auto。 */
  load(): ThemeProfile {
    const theme = this.store_.load().theme;
    return new ThemeProfile(normalizeThemeAccent(theme.color), decodeModeLine(theme.mode));
  }

  /** 持久化档案并广播；未知色值经 normalize 白名单拦截。 */
  save(profile: ThemeProfile): void {
    const color: ThemeAccent = normalizeThemeAccent(profile.color);
    const mode: ThemeMode = profile.mode;
    this.store_.update((data: AyakaleafSettingsData): void => {
      data.theme.color = color;
      data.theme.mode = encodeModeLine(mode);
    });
    broadcastThemeSelection(new ThemeSelection(mode, color));
  }

  /** 以全局主题事务通货读取（事务/页面层入口）。 */
  loadSelection(): ThemeSelection {
    return this.load().toSelection();
  }

  /** 以全局主题事务通货保存。 */
  saveSelection(selection: ThemeSelection): void {
    this.save(ThemeProfile.fromSelection(selection));
  }
}

/** 页面快速取当前主题：优先 AppStorage 广播值，未广播时回退读文件。 */
export function currentThemeSelection(context: common.Context): ThemeSelection {
  const raw: string | undefined = AppStorage.get<string>(THEME_PROFILE_APPSTORAGE_KEY);
  if (typeof raw === 'string' && raw.length > 0) {
    return decodeThemeSelection(raw);
  }
  return new ThemeProfileStore(context).loadSelection();
}
