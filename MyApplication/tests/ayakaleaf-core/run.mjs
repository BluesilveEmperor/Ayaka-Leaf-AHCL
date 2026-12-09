/**
 * Ayakaleaf 核心纯逻辑回归（T069）。
 *
 * 测的是「真生产代码」，不是复述实现的影子实现：
 *   1. agent.js 纯函数（邀请码校验/提取、TOML 生成、备份归档成员白名单）直接 require；
 *   2. 生产 .ets（InviteCode / AyakaleafLanguages / FeatureEnvironment / StackManifest /
 *      TemplateLibrary.parseManifest）转译后执行，SDK 边界（cryptoFramework / commons /
 *      ShareChannel / RegistrationMode）用可观测替身；
 *   3. 邀请码协议做 App 侧（InviteCode）与 Agent 侧（agent.js）双实现一致性对照；
 *   4. rawfile 真实资源数据级校验：模板清单 schema + 逐 zip SHA256 + zip 内 entry 存在性、
 *      VM 引导件齐全；
 *   5. 依赖文件系统的 agent.js 函数（readBootstrapSettings / renderNginx /
 *      runSymbolPatch）经 worker.cjs 在夹具 --root/--share 下离线验证（stdout 会被
 *      agent.js 的 log() 污染，结果走 JSON 文件回传）。
 *
 * 不测：需要真机 / 需要 VM / 需要 sh 的路径（renderLanguageConfig）。
 *
 * 用法：
 *   node tests/ayakaleaf-core/run.mjs --typescript "<DevEco hvigor>/node_modules/typescript"
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { createRequire } from 'node:module';
import { fork } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const tsIndex = process.argv.indexOf('--typescript');
if (tsIndex < 0 || !process.argv[tsIndex + 1]) {
  throw new Error('需要 --typescript <TypeScript 包路径>');
}
const ts = require(path.resolve(process.argv[tsIndex + 1]));

const here = path.dirname(fileURLToPath(import.meta.url));
const appRoot = path.resolve(here, '../..');
const rawfileDir = path.join(appRoot, 'entry/src/main/resources/rawfile/ayakaleaf');
const featureDir = path.join(appRoot, 'feature_ayakaleaf/src/main/ets');
const agent = require(path.join(rawfileDir, 'vm/agent.js'));
let passed = 0;

/** base31 字母表：协议规格，PCL CollabCode.cs / agent.js / InviteCode.ets 四方一致。 */
const ALPHABET = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';

/** 转译并执行生产 .ets；SDK / 邻模块边界全部显式替身，漏一个立即报错。 */
function loadEts(rel, imports = {}) {
  const source = fs.readFileSync(path.join(featureDir, rel + '.ets'), 'utf8');
  const out = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  });
  const exports = {};
  new Function('exports', 'require', out.outputText)(exports, id => {
    if (!(id in imports)) throw new Error('未提供边界替身: ' + id);
    return imports[id];
  });
  return exports;
}

/** 每项独立打印真实断言结果；失败立即使进程非零退出。 */
async function check(name, run) {
  await run();
  passed++;
  process.stdout.write('PASS ' + name + '\n');
}

const sha256Hex = data => crypto.createHash('sha256').update(data).digest('hex');
const sha256File = file => sha256Hex(fs.readFileSync(file));

// ============================================================
// 1. agent.js 纯函数
// ============================================================

await check('agent: 黄金向量 23456789ABCDEFGS 通过校验，任意单位改动必被检出', () => {
  assert.ok(agent.collabChecksumOk('23456789ABCDEFGS'));
  for (let i = 0; i < 16; i++) {
    for (const c of ALPHABET) {
      const mutated = '23456789ABCDEFGS'.substring(0, i) + c + '23456789ABCDEFGS'.substring(i + 1);
      if (mutated === '23456789ABCDEFGS') continue;
      assert.ok(!agent.collabChecksumOk(mutated), `位置 ${i} 改成 ${c} 应失效`);
    }
  }
});

await check('agent: 长度/字母表外字符/非串输入一律拒绝', () => {
  assert.ok(!agent.collabChecksumOk('23456789ABCDEFG'));   // 15 位
  assert.ok(!agent.collabChecksumOk('23456789ABCDEFGS2')); // 17 位
  assert.ok(!agent.collabChecksumOk('23456789ABCDEFGI'));  // I 不在字母表
  assert.ok(!agent.collabChecksumOk('23456789ABCDEFG0'));  // 0 不在字母表
  assert.ok(!agent.collabChecksumOk(''));
  assert.ok(!agent.collabChecksumOk(null));
  assert.ok(!agent.collabChecksumOk(undefined));
});

await check('agent: 校验位下标对任意前 15 位唯一存在且与 checksumOk 互补', () => {
  const samples = ['23456789ABCDEFG', 'ZZZZZZZZZZZZZZZ', '2AAAAAAAAAAAAAA', 'WWWWWWWWWWWWWWW'];
  for (const first of samples) {
    let completing = 0;
    for (const c of ALPHABET) {
      if (agent.collabChecksumOk(first + c)) completing++;
    }
    assert.equal(completing, 1, `前缀 ${first} 的补位字符应唯一`);
    const idx = agent.collabCheckDigitIndex(first);
    assert.ok(agent.collabChecksumOk(first + ALPHABET[idx]));
  }
});

const FIND_BATTERY = [
  ['A/2345-6789-ABCD-EFGS', 'A/2345-6789-ABCD-EFGS'],
  ['2345-6789-ABCD-EFGS', 'A/2345-6789-ABCD-EFGS'],          // 缺 A/ 前缀
  ['a/2345 6789 abcd efgs', 'A/2345-6789-ABCD-EFGS'],        // 小写 + 空格分隔
  ['邀请码：A/2345-6789-ABCD-EFGS，请在五分钟内使用', 'A/2345-6789-ABCD-EFGS'],
  ['A/2345-6789-ABCD-EFGS-EXTRA', 'A/2345-6789-ABCD-EFGS'],  // 尾部噪声忽略
  ['A/2345-678D-ABCD-EFGS', null],                            // 中段破坏
  ['A/2345-6789-ABCD-EFGX', null],                            // 校验位破坏
  ['A/2345-6789-ABCD-EFG', null],                             // 15 位不足
  ['A/1234-6789-ABCD-EFGS', null],                            // 1 不在字母表
  ['', null],
];

await check('agent: collabFindCode 从任意粘贴文本提取规范码，坏码一律 null', () => {
  for (const [text, expected] of FIND_BATTERY) {
    assert.equal(agent.collabFindCode(text), expected, JSON.stringify(text));
  }
  assert.equal(agent.collabFindCode(null), null);
  assert.equal(agent.collabFindCode(undefined), null);
  assert.equal(agent.collabFindCode(12345), null);
});

await check('agent: collabBuildToml 输出字段齐全（监听/白名单/网络身份/节点/flags）', () => {
  const toml = agent.collabBuildToml({
    hostname: 'ayaka-host-AB23CD45',
    networkName: 'ayaka-collab-AB23CD45',
    networkSecret: 'EF67GH89',
    tcpWhitelist: ['192.168.1.5', '10.0.0.8'],
  });
  assert.ok(toml.includes('hostname = "ayaka-host-AB23CD45"'));
  assert.ok(toml.includes('dhcp = true'));
  assert.ok(toml.includes('listeners = ["tcp://0.0.0.0:0", "udp://0.0.0.0:0"]'));
  assert.ok(toml.includes('tcp_whitelist = ["192.168.1.5", "10.0.0.8"]'));
  assert.ok(toml.includes('udp_whitelist = []'));
  assert.ok(toml.includes('network_name = "ayaka-collab-AB23CD45"'));
  assert.ok(toml.includes('network_secret = "EF67GH89"'));
  for (const uri of ['tcp://225284.xyz:11010', 'tcp://easytier.weiai.org.cn:11010',
    'udp://et.basd1.de:11010', 'wss://et.chinokou.cn', 'https://et-public.lctn.top']) {
    assert.ok(toml.includes(`uri = "${uri}"`), '缺少公共节点 ' + uri);
  }
  assert.ok(toml.includes('no_tun = true'));
  assert.ok(toml.includes('latency_first = true'));
  assert.ok(toml.includes('enable_kcp_proxy = true'));
  assert.ok(toml.includes('enable_quic_proxy = true'));
  assert.ok(toml.includes('data_compress_algo = 2'));
  assert.ok(toml.includes('private_mode = true'));
  assert.ok(toml.includes('p2p_only = false'));
});

await check('agent: TOML 字符串转义处理引号与反斜杠', () => {
  const toml = agent.collabBuildToml({
    hostname: 'a"b\\c',
    networkName: 'n',
    networkSecret: 's',
    tcpWhitelist: [],
  });
  assert.ok(toml.includes('hostname = "a\\"b\\\\c"'), toml.split('\n')[0]);
  assert.ok(toml.includes('tcp_whitelist = []'));
});

await check('agent: validateArchiveMembers 白名单 + 路径穿越拒绝', () => {
  assert.deepEqual(agent.RESTORE_ALLOWED_TOPS, ['mongo', 'redis', 'overleaf']);
  agent.validateArchiveMembers(['mongo/dump.bson', 'redis/appendonly.aof', 'overleaf/files/x.pdf']);
  assert.throws(() => agent.validateArchiveMembers([]), /归档是空的/);
  assert.throws(() => agent.validateArchiveMembers(null), /归档是空的/);
  assert.throws(() => agent.validateArchiveMembers(['/abs/path']), /绝对路径/);
  assert.throws(() => agent.validateArchiveMembers(['mongo/../escape']), /上跳路径/);
  assert.throws(() => agent.validateArchiveMembers(['etc/passwd']), /白名单外/);
});

// ============================================================
// 2. InviteCode（真实生产代码 + cryptoFramework 替身）
// ============================================================

/** 确定性随机替身：字节序列耗尽立即抛错（防止静默循环产出错误结论）。 */
function deterministicCryptoFramework(bytes) {
  let i = 0;
  return {
    '@kit.CryptoArchitectureKit': {
      cryptoFramework: {
        createRandom: () => ({
          generateRandomSync: () => {
            if (i >= bytes.length) throw new Error('替身随机字节已耗尽');
            return { data: new Uint8Array([bytes[i++]]) };
          },
        }),
      },
    },
  };
}

const inviteCode = loadEts('collab/InviteCode', deterministicCryptoFramework([]));
const IC = inviteCode.InviteCode;

await check('InviteCode: 拒绝采样字节 >=248 全部丢弃，create() 产出黄金向量', () => {
  // 每位先喂一个 250（>=248，必须被拒绝），再喂有效字节 1..15。
  const bytes = [];
  for (let i = 0; i < 15; i++) bytes.push(250, i + 1);
  const ic = loadEts('collab/InviteCode', deterministicCryptoFramework(bytes));
  const code = ic.InviteCode.create();
  assert.equal(code, 'A/3456-789A-BCDE-FGH2');
  assert.ok(ic.InviteCode.isValid(code));
  assert.equal(agent.collabFindCode(code), code);
});

await check('InviteCode: 真随机字节生成的码全部可通过双端校验', () => {
  const ic = loadEts('collab/InviteCode', {
    '@kit.CryptoArchitectureKit': {
      cryptoFramework: {
        createRandom: () => ({
          generateRandomSync: () => ({ data: new Uint8Array(crypto.randomBytes(1)) }),
        }),
      },
    },
  });
  const shape = /^A\/[2-9A-HJKMNP-Z]{4}-[2-9A-HJKMNP-Z]{4}-[2-9A-HJKMNP-Z]{4}-[2-9A-HJKMNP-Z]{4}$/;
  for (let i = 0; i < 20; i++) {
    const code = ic.InviteCode.create();
    assert.match(code, shape);
    assert.ok(agent.collabChecksumOk(code.substring(2).replace(/-/g, '')));
    assert.equal(agent.collabFindCode(code), code);
  }
});

await check('InviteCode 与 agent.js: 邀请码识别逐例一致（三方对齐回归）', () => {
  for (const [text, agentExpect] of FIND_BATTERY) {
    const expected = agentExpect === null ? '' : agentExpect;
    assert.equal(IC.find(text), expected, JSON.stringify(text));
    assert.equal(agent.collabFindCode(text), agentExpect, JSON.stringify(text));
  }
  assert.equal(IC.isValid('A/2345-6789-ABCD-EFGS'), true);
  assert.equal(IC.isValid('A/2345-678D-ABCD-EFGS'), false);
  assert.equal(IC.isValid('拿错码了'), false);
});

// ============================================================
// 3. AyakaleafLanguages（真实生产代码）
// ============================================================

const languages = loadEts('service/AyakaleafLanguages', {
  commons: { AYAKALEAF_DEFAULT_LANGUAGES: ['en', 'zh-CN'] },
});
const L = languages.AyakaleafLanguages;

await check('Languages: 内置表 18 种、en 首位、代码唯一、含 zh-CN', () => {
  const list = languages.AYAKALEAF_LANGUAGES;
  assert.equal(list.length, 18);
  assert.equal(list[0].code, 'en');
  assert.equal(new Set(list.map(l => l.code)).size, 18);
  assert.ok(list.some(l => l.code === 'zh-CN'));
});

await check('Languages: normalize 兼容旧值 zh、大小写不敏感、未知回落 en', () => {
  assert.equal(L.normalize('zh'), 'zh-CN');
  assert.equal(L.normalize('ZH-CN'), 'zh-CN');
  assert.equal(L.normalize('  de  '), 'de');
  assert.equal(L.normalize('xx'), 'en');
  assert.equal(L.normalize(null), 'en');
  assert.equal(L.normalize(undefined), 'en');
});

await check('Languages: enabled 空列表保 en、去重、未知码剔除', () => {
  assert.deepEqual(L.enabled([]), ['en']);
  assert.deepEqual(L.enabled(null), ['en']);
  assert.deepEqual(L.enabled(['en', 'en', 'zh', 'zh-CN']), ['en', 'zh-CN']);
  assert.deepEqual(L.enabled(['xx', 'fr']), ['en', 'fr']);
  assert.deepEqual(L.enabled(['de', 'zh-CN']), ['en', 'de', 'zh-CN']);
  assert.deepEqual(L.defaults(), ['en', 'zh-CN']);
});

await check('Languages: 端口分配 en 占主端口、序号递增、未启用回落主端口', () => {
  const enabled = ['en', 'de', 'zh-CN'];
  assert.equal(L.portOf('en', enabled, 8080), 8080);
  assert.equal(L.portOf('de', enabled, 8080), 8081);
  assert.equal(L.portOf('zh-CN', enabled, 8080), 8082);
  assert.equal(L.portOf('zh', enabled, 8080), 8082);      // 旧别名同端口
  assert.equal(L.portOf('fr', enabled, 8080), 8080);      // 未启用
  assert.equal(L.urlFor('de', 'h', 8080, enabled), 'http://h:8081');
  assert.equal(L.urlFor('fr', ' h ', 8080, enabled), 'http://h:8080');
  assert.equal(L.indexOf('zh', enabled), 2);
});

await check('Languages: isEnabled / isSupported / nativeName 识别口径', () => {
  const enabled = ['en', 'zh-CN'];
  assert.equal(L.isEnabled('zh', enabled), true);
  assert.equal(L.isEnabled('fr', enabled), false);
  assert.equal(L.isSupported('fr'), true);
  assert.equal(L.isSupported('zh'), true);
  assert.equal(L.isSupported('ZH-CN'), true);
  assert.equal(L.isSupported('xx'), false, '未知代码必须能被拒绝（不能经 normalize 回落 en 而放行）');
  assert.equal(L.isSupported(''), false);
  assert.equal(L.nativeName('zh'), '简体中文');
  assert.equal(L.nativeName('xx'), 'English');
});

await check('Languages: 子域键历史约定 en→www、zh-CN→zh、其余自名', () => {
  assert.equal(L.subdomainKey('en'), 'www');
  assert.equal(L.subdomainKey('zh-CN'), 'zh');
  assert.equal(L.subdomainKey('zh'), 'zh');
  assert.equal(L.subdomainKey('de'), 'de');
});

await check('Languages: mappingJson 端口递增 + 局域网时登记 -local 隐藏条目', () => {
  const enabled = ['en', 'de', 'zh-CN'];
  const open = JSON.parse(L.mappingJson('192.168.1.5', 8080, enabled, true));
  assert.deepEqual(Object.keys(open), ['www', 'de', 'zh', 'www-local', 'de-local', 'zh-local']);
  assert.equal(open.www.url, 'http://192.168.1.5:8080');
  assert.equal(open.de.url, 'http://192.168.1.5:8081');
  assert.equal(open.zh.url, 'http://192.168.1.5:8082');
  assert.equal(open['zh-local'].url, 'http://localhost:8082');
  assert.equal(open['zh-local'].hide, true);
  assert.equal(open['zh-local'].lngCode, 'zh-CN');
  const closed = JSON.parse(L.mappingJson('192.168.1.5', 8080, enabled, false));
  assert.deepEqual(Object.keys(closed), ['www', 'de', 'zh']);
  // host 为空 → localhost；localhost + lanOpen 不重复登记 -local
  assert.deepEqual(Object.keys(JSON.parse(L.mappingJson('', 8080, enabled, true))), ['www', 'de', 'zh']);
});

// ============================================================
// 4. FeatureEnvironment（真实生产代码）
// ============================================================

const shareChannelMock = {
  ShareChannel: {
    sha256Bytes: bytes => sha256Hex(bytes),
    sha256File: file => sha256File(file),
  },
};
const registrationModeMock = {
  RegistrationMode: { OPEN: 'open', DOMAIN_LIST: 'domain_list', CLOSED: 'closed' },
};
const featureEnv = loadEts('service/FeatureEnvironment', {
  commons: { stringToUtf8: text => Buffer.from(text, 'utf8') },
  '../engine/ShareChannel': shareChannelMock,
  './AyakaleafSettings': registrationModeMock,
});
const FE = featureEnv.FeatureEnvironment;
const RM = registrationModeMock.RegistrationMode;
/** 生产 emptyFeatureConfig() 不收覆盖参——测试侧用 assign 合成覆盖配置。 */
const cfg = overrides => Object.assign(featureEnv.emptyFeatureConfig(), overrides);
const sec = overrides => Object.assign(featureEnv.emptyFeatureSecrets(), overrides);

const keysOf = env => env.map(pair => pair.key);

await check('FeatureEnvironment: 全关配置产出空变量表（默认不外发）', () => {
  assert.deepEqual(FE.build(featureEnv.emptyFeatureConfig(), featureEnv.emptyFeatureSecrets()), []);
});

await check('FeatureEnvironment: gitBridge 三件套', () => {
  const env = FE.build(cfg({ gitBridge: true }), featureEnv.emptyFeatureSecrets());
  assert.deepEqual(keysOf(env), ['GIT_BRIDGE_ENABLED', 'GIT_BRIDGE_HOST', 'GIT_BRIDGE_PORT']);
  assert.equal(env[1].value, '127.0.0.1');
  assert.equal(env[2].value, '8000');
});

await check('FeatureEnvironment: AI 凭据不全时一个变量都不注入', () => {
  const config = cfg({
    ai: true, aiBaseUrl: 'https://llm', aiModel: 'gpt', aiTokenQuota: 1000,
  });
  const env = FE.build(config, featureEnv.emptyFeatureSecrets());
  assert.ok(keysOf(env).every(key => !key.startsWith('AI_')));
});

await check('FeatureEnvironment: AI 齐全时注入全套，配额与可选模型按需', () => {
  const config = cfg({
    ai: true, aiBaseUrl: ' https://llm ', aiModel: 'gpt',
    aiImageModel: 'vision', aiPdfModel: 'pdf', aiTokenQuota: 500,
  });
  const secrets = sec({ aiApiKey: ' sk-1 ' });
  const env = FE.build(config, secrets);
  assert.deepEqual(keysOf(env), ['AI_ENABLED', 'AI_BASE_URL', 'AI_API_KEY', 'AI_MODEL',
    'AI_IMAGE_MODEL', 'AI_PDF_MODEL', 'AI_TOKEN_QUOTA', 'AI_TOKEN_QUOTA_PERIOD']);
  assert.equal(env[1].value, 'https://llm');
  assert.equal(env[2].value, 'sk-1');
  assert.equal(env[6].value, '500');
  assert.equal(env[7].value, 'month');
  const noOptional = FE.build(
    cfg({ ai: true, aiBaseUrl: 'u', aiModel: 'm', aiTokenQuota: 0 }),
    sec({ aiApiKey: 'k' }));
  assert.ok(!keysOf(noOptional).includes('AI_IMAGE_MODEL'));
  assert.ok(!keysOf(noOptional).includes('AI_TOKEN_QUOTA'));
});

await check('FeatureEnvironment: 模板画廊开关与可选过滤', () => {
  const env = FE.build(cfg({
    templateGallery: true, templatesUserId: 'u1', templateCategories: 'a,b',
  }), featureEnv.emptyFeatureSecrets());
  assert.deepEqual(keysOf(env), ['OVERLEAF_TEMPLATE_GALLERY', 'OVERLEAF_TEMPLATES_USER_ID',
    'OVERLEAF_TEMPLATE_CATEGORIES']);
  const bare = FE.build(cfg({ templateGallery: true }),
    featureEnv.emptyFeatureSecrets());
  assert.deepEqual(keysOf(bare), ['OVERLEAF_TEMPLATE_GALLERY']);
});

await check('FeatureEnvironment: 三方同步硬依赖 gitBridge 且四件套齐全才注入', () => {
  const config = cfg({
    gitBridge: true,
    githubSync: true, githubSyncUrl: 'https://gh', githubClientId: 'ghi',
    gitlabSync: true, gitlabSyncUrl: 'https://gl', gitlabClientId: 'gli',
    giteaSync: true, giteaSyncUrl: 'https://gt', giteaClientId: 'gti',
  });
  const secrets = sec({
    githubClientSecret: 'ghs', gitlabClientSecret: 'gls', giteaClientSecret: 'gts',
  });
  const env = FE.build(config, secrets);
  for (const prefix of ['GITHUB_SYNC_', 'GITLAB_SYNC_', 'GITEA_SYNC_']) {
    assert.ok(env.some(pair => pair.key === prefix + 'ENABLED'), prefix);
    assert.ok(env.some(pair => pair.key === prefix + 'URL'), prefix);
    assert.ok(env.some(pair => pair.key === prefix + 'CLIENT_ID'), prefix);
    assert.ok(env.some(pair => pair.key === prefix + 'CLIENT_SECRET'), prefix);
  }
  // 无 bridge：同步全部不注入
  const noBridge = FE.build(cfg({
    githubSync: true, githubClientId: 'ghi',
  }), sec({ githubClientSecret: 's' }));
  assert.ok(!keysOf(noBridge).includes('GITHUB_SYNC_ENABLED'));
  // bridge 在但 secret 缺：同样不注入
  const noSecret = FE.build(cfg({
    gitBridge: true, githubSync: true, githubClientId: 'ghi',
  }), featureEnv.emptyFeatureSecrets());
  assert.ok(!keysOf(noSecret).includes('GITHUB_SYNC_ENABLED'));
  // token 加密口令只在提供时注入
  const withCipher = FE.build(cfg({
    gitBridge: true, githubSync: true, githubClientId: 'ghi',
  }), sec({
    githubClientSecret: 's', githubTokenCipherPassword: 'pw',
  }));
  assert.ok(withCipher.some(pair => pair.key === 'GITHUB_TOKEN_CIPHER_PASSWORD'));
});

await check('FeatureEnvironment: Zotero+Mendeley 合并为单条 ENABLED_LINKED_FILE_TYPES', () => {
  const config = cfg({
    zotero: true, zoteroClientId: 'zid', mendeley: true, mendeleyClientId: 'mid',
  });
  const secrets = sec({ zoteroClientSecret: 'zs', mendeleyClientSecret: 'ms' });
  const env = FE.build(config, secrets);
  const merged = env.filter(pair => pair.key === 'ENABLED_LINKED_FILE_TYPES');
  assert.equal(merged.length, 1, '分两次 push 会互相覆盖，必须一次算完');
  assert.equal(merged[0].value, 'project_file,project_output_file,zotero,mendeley');
  const zoteroOnly = FE.build(cfg({ zotero: true, zoteroClientId: 'zid' }),
    sec({ zoteroClientSecret: 'zs' }));
  assert.equal(zoteroOnly.find(pair => pair.key === 'ENABLED_LINKED_FILE_TYPES').value,
    'project_file,project_output_file,zotero');
});

await check('FeatureEnvironment: recaptcha 凭据成对、hibp 独立开关', () => {
  const half = FE.build(cfg({ recaptcha: true, recaptchaSiteKey: 'site' }),
    featureEnv.emptyFeatureSecrets());
  assert.ok(!keysOf(half).includes('RECAPTCHA_SITE_KEY'));
  const full = FE.build(cfg({ recaptcha: true, recaptchaSiteKey: 'site' }),
    sec({ recaptchaSecretKey: 'sec' }));
  assert.deepEqual(keysOf(full), ['RECAPTCHA_SITE_KEY', 'RECAPTCHA_SECRET_KEY']);
  const hibp = FE.build(cfg({ hibp: true }), featureEnv.emptyFeatureSecrets());
  assert.deepEqual(keysOf(hibp), ['HAVE_I_BEEN_PWNED_ENABLED']);
});

await check('FeatureEnvironment: 品牌化四项按需注入并去空白', () => {
  const env = FE.build(cfg({
    brandName: ' MyLab ', navTitle: '研究台',
    headerImageUrl: 'https://h.png', headerImageUrlDark: 'https://hd.png',
  }), featureEnv.emptyFeatureSecrets());
  assert.deepEqual(keysOf(env), ['OVERLEAF_APP_NAME', 'OVERLEAF_NAV_TITLE',
    'OVERLEAF_HEADER_IMAGE_URL', 'OVERLEAF_HEADER_IMAGE_URL_DARK']);
  assert.equal(env[0].value, 'MyLab');
});

await check('FeatureEnvironment: 注册策略三态（不注入即关闭）', () => {
  assert.deepEqual(FE.buildRegistration(cfg({ registrationMode: RM.OPEN })),
    [{ key: 'OVERLEAF_ALLOW_PUBLIC_REGISTRATION', value: 'true' }]);
  const domainList = FE.buildRegistration(cfg({
    registrationMode: RM.DOMAIN_LIST, registrationDomains: [' edu.cn ', '', 'ac.cn'],
  }));
  assert.deepEqual(domainList, [{ key: 'OVERLEAF_ALLOW_PUBLIC_REGISTRATION', value: 'edu.cn,ac.cn' }]);
  assert.deepEqual(FE.buildRegistration(cfg({
    registrationMode: RM.DOMAIN_LIST, registrationDomains: [],
  })), []);
  assert.deepEqual(FE.buildRegistration(cfg({
    registrationMode: RM.CLOSED,
  })), []);
});

await check('FeatureEnvironment: 高级透传解析（注释/空行/首个等号分割/base64 值）', () => {
  const parsed = FE.parseAdvancedEnv([
    '# 注释',
    '',
    'SSO_BASE=dGVzdA==',
    'BROKEN LINE NO EQ',
    '=NOKEY',
    'SPACED_KEY = spaced value',
  ].join('\n'));
  assert.deepEqual(parsed, [
    { key: 'SSO_BASE', value: 'dGVzdA==' },
    { key: 'SPACED_KEY', value: 'spaced value' },
  ]);
  assert.deepEqual(FE.parseAdvancedEnv(''), []);
});

await check('FeatureEnvironment: 高级透传放在末尾可覆盖内置项', () => {
  const env = FE.build(cfg({
    hibp: true, advancedEnv: 'HAVE_I_BEEN_PWNED_ENABLED=false',
  }), featureEnv.emptyFeatureSecrets());
  assert.equal(env[env.length - 1].key, 'HAVE_I_BEEN_PWNED_ENABLED');
  assert.equal(env[env.length - 1].value, 'false');
});

await check('FeatureEnvironment: 指纹与顺序无关且等于独立 SHA-256 预言', () => {
  const env = [{ key: 'B', value: '2' }, { key: 'A', value: '1' }];
  const expected = sha256Hex('A=1\nB=2').substring(0, 16);
  assert.equal(FE.fingerprint(env), expected);
  assert.equal(FE.fingerprint([env[1], env[0]]), expected);
  assert.match(FE.fingerprint(env), /^[0-9a-f]{16}$/);
  assert.notEqual(FE.fingerprint([{ key: 'A', value: '9' }]), FE.fingerprint([{ key: 'A', value: '1' }]));
});

await check('FeatureEnvironment: profileFingerprint 覆盖语言/端口/局域网且等于独立预言', () => {
  const env = [{ key: 'X', value: '1' }];
  const expected = sha256Hex([
    'AYAKALEAF_ENABLED_LANGUAGES=en,zh-CN',
    'AYAKALEAF_LAN_OPEN=0',
    'AYAKALEAF_SITE_PORT=8080',
    'X=1',
  ].sort().join('\n')).substring(0, 16);
  assert.equal(FE.profileFingerprint(env, ['en', 'zh-CN'], 8080, false), expected);
  assert.notEqual(FE.profileFingerprint(env, ['en', 'zh-CN'], 8080, true), expected);
  assert.notEqual(FE.profileFingerprint(env, ['en', 'ja'], 8080, false), expected);
  assert.notEqual(FE.profileFingerprint(env, ['en', 'zh-CN'], 8081, false), expected);
});

await check('FeatureEnvironment: toEnvFile 逐行 KEY=VALUE 且末尾换行', () => {
  assert.equal(FE.toEnvFile([{ key: 'A', value: '1' }, { key: 'B', value: '2' }]), 'A=1\nB=2\n');
  assert.equal(FE.toEnvFile([]), '');
});

// ============================================================
// 5. StackManifest（真实生产代码）
// ============================================================

const APP_VERSION_MOCK = '2.4.0';
const stackManifest = loadEts('service/StackManifest', {
  commons: {
    AppLogger: { warn: () => {} },
    LOG_DOMAIN_AYAKALEAF: 0x0B00,
    APP_VERSION: APP_VERSION_MOCK,
  },
  '../engine/ShareChannel': shareChannelMock,
});
const SM = stackManifest.StackManifest;

const manifestJson = overrides => JSON.stringify(Object.assign({
  schemaVersion: 1, stackVersion: '1.2.0', archive: 'stack.7z',
}, overrides));

await check('StackManifest: 合法整包清单解析并保留字段', () => {
  const r = SM.parse(manifestJson({
    minAmclVersion: '2.3.0',
    changelog: ['修复编译', '新增协作'],
    baseUrl: 'https://dl/v1.2.0',
    artifacts: [{ path: 'stack.7z', sha256: 'a'.repeat(64), size: 10 }],
  }));
  assert.equal(r.ok, true);
  assert.equal(r.manifest.stackVersion, '1.2.0');
  assert.equal(r.manifest.artifacts.length, 1);
  assert.equal(r.manifest.changelog.length, 2);
});

await check('StackManifest: 分片清单乱序输入按 .001/.002/.003 重排', () => {
  const r = SM.parse(manifestJson({
    archive: undefined,
    chunks: ['pkg.7z.003', 'pkg.7z.001', 'pkg.7z.002'],
  }));
  assert.equal(r.ok, true);
  assert.deepEqual(r.manifest.chunks, ['pkg.7z.001', 'pkg.7z.002', 'pkg.7z.003']);
});

await check('StackManifest: 结构错误逐例拒绝且 reason 可展示', () => {
  const cases = [
    ['', '清单内容为空'],
    ['not json', '清单不是合法 JSON'],
    [manifestJson({ stackVersion: '' }), '缺少 stackVersion'],
    [manifestJson({ chunks: ['a.7z.001'] }), '同时给了 archive 与 chunks'],
    [JSON.stringify({ stackVersion: '1.0.0' }), '既没有 archive 也没有 chunks'],
    [manifestJson({ archive: undefined, chunks: ['a/b.7z.001'] }), '分片名不合法'],
    [manifestJson({ archive: '../evil.7z' }), 'stack 包名不合法'],
    [manifestJson({ artifacts: [{ path: 'x/../y', sha256: 'a'.repeat(64) }] }), '制品路径不合法'],
    [manifestJson({ artifacts: [{ path: 'ok.7z', sha256: 'abc' }] }), 'sha256 格式不正确'],
  ];
  for (const [text, reasonPart] of cases) {
    const r = SM.parse(text);
    assert.equal(r.ok, false, text);
    assert.equal(r.manifest, null);
    assert.ok(r.reason.includes(reasonPart), `${text} → ${r.reason}`);
  }
});

await check('StackManifest: 版本比较数字段优先（1.2 < 1.10）、预发布宽容', () => {
  assert.ok(SM.compareVersion('1.2.9', '1.10.0') < 0);
  assert.ok(SM.compareVersion('1.10.0', '1.2.9') > 0);
  assert.equal(SM.compareVersion('1.2.0-beta.1', '1.2.0'), 0);
  assert.equal(SM.compareVersion('2.4.0', '2.4'), 0);
  assert.equal(SM.compareVersion('2.4.0', '2.4.0'), 0);
});

await check('StackManifest: amclSatisfied 按当前版本判定且提示语含双版本', () => {
  const withMin = min => SM.parse(manifestJson({ minAmclVersion: min })).manifest;
  assert.equal(SM.amclSatisfied(withMin('2.5.0')), false);
  assert.equal(SM.amclSatisfied(withMin('2.3.0')), true);
  assert.equal(SM.amclSatisfied(SM.parse(manifestJson({})).manifest), true);
  assert.equal(SM.amclSatisfied(null), true);
  const text = SM.amclRequirementText(withMin('2.5.0'));
  assert.ok(text.includes('2.5.0') && text.includes(APP_VERSION_MOCK));
  assert.equal(SM.amclRequirementText(null), '');
});

await check('StackManifest: 变体缺省按 full、未知原样、错配文案含双方名称', () => {
  const withVariant = variant => SM.parse(manifestJson({ variant })).manifest;
  assert.equal(SM.variantOf(withVariant(undefined)), 'full');
  assert.equal(SM.variantOf(withVariant(' cn ')), 'cn');
  assert.equal(SM.variantOf(withVariant('edu')), 'edu');
  assert.equal(SM.variantOf(null), 'full');
  assert.ok(SM.variantMatches(withVariant('cn'), 'cn'));
  assert.ok(!SM.variantMatches(withVariant('cn'), 'full'));
  assert.equal(SM.variantLabel('full'), '完整版');
  assert.equal(SM.variantLabel('cn'), '中文常用版');
  assert.equal(SM.variantLabel('hs'), '高中版');
  assert.equal(SM.variantLabel('edu'), 'edu');
  const mismatch = SM.variantMismatchText(withVariant('cn'), 'full');
  assert.ok(mismatch.includes('中文常用版') && mismatch.includes('完整版'));
});

await check('StackManifest: expectedFiles 去重、urlFor 制品直链优先、digestOf 归一大小写', () => {
  const m = SM.parse(manifestJson({
    archive: undefined,
    chunks: ['p.7z.001', 'p.7z.002'],
    baseUrl: 'https://dl.example.com',
    artifacts: [
      { path: 'p.7z.001', sha256: 'A'.repeat(64), url: 'https://mirror/p.7z.001' },
      { path: 'sig.txt', sha256: 'b'.repeat(64) },
    ],
  })).manifest;
  assert.deepEqual(SM.expectedFiles(m), ['p.7z.001', 'p.7z.002', 'sig.txt']);
  assert.equal(SM.urlFor(m, 'p.7z.001'), 'https://mirror/p.7z.001');
  assert.equal(SM.urlFor(m, 'p.7z.002'), 'https://dl.example.com/p.7z.002');
  assert.equal(SM.urlFor(m, 'sig.txt'), 'https://dl.example.com/sig.txt');
  assert.equal(SM.digestOf(m, 'p.7z.001'), 'a'.repeat(64));
  assert.equal(SM.digestOf(m, 'missing'), '');
  const trailingSlash = SM.parse(manifestJson({ baseUrl: 'https://x/' })).manifest;
  assert.equal(SM.urlFor(trailingSlash, 'stack.7z'), 'https://x/stack.7z');
  const noBase = SM.parse(manifestJson({})).manifest;
  assert.equal(SM.urlFor(noBase, 'stack.7z'), '');
  assert.deepEqual(SM.expectedFiles(null), []);
});

await check('StackManifest: sortChunks 按分片序号数值排序', () => {
  assert.deepEqual(SM.sortChunks(['a.7z.010', 'a.7z.002', 'a.7z.001']),
    ['a.7z.001', 'a.7z.002', 'a.7z.010']);
});

await check('StackManifest: verifyIncoming 摘要一致/不一致/缺失三分支', () => {
  const tempBase = fs.mkdtempSync(path.join(os.tmpdir(), 'deveco', 't069-verify-'));
  try {
    fs.writeFileSync(path.join(tempBase, 'one.bin'), 'alpha');
    fs.writeFileSync(path.join(tempBase, 'two.bin'), 'beta');
    const manifestOf = artifacts => SM.parse(manifestJson({
      archive: undefined, chunks: ['p.7z.001'], artifacts,
    })).manifest;
    const channel = { incomingDir: () => tempBase };
    const good = SM.verifyIncoming(channel, manifestOf([
      { path: 'one.bin', sha256: sha256Hex('alpha') },
      { path: 'two.bin', sha256: sha256Hex('beta') },
    ]));
    assert.equal(good.ok, true);
    assert.equal(good.checked, 2);
    assert.deepEqual(good.failures, []);
    const mismatch = SM.verifyIncoming(channel, manifestOf([
      { path: 'one.bin', sha256: '0'.repeat(64) },
    ]));
    assert.equal(mismatch.ok, false);
    assert.ok(mismatch.failures[0].includes('摘要不一致'));
    const missing = SM.verifyIncoming(channel, manifestOf([
      { path: 'gone.bin', sha256: '0'.repeat(64) },
    ]));
    assert.equal(missing.ok, false);
    assert.ok(missing.failures[0].includes('文件缺失或不可读'));
    const empty = SM.verifyIncoming(channel, null);
    assert.equal(empty.ok, true);
    assert.equal(empty.checked, 0);
  } finally {
    fs.rmSync(tempBase, { recursive: true, force: true });
  }
});

// ============================================================
// 6. TemplateLibrary.parseManifest（真实生产代码）
// ============================================================

const templateLibrary = loadEts('templates/TemplateLibrary', {
  '@kit.AbilityKit': { common: {} },
  '@kit.CoreFileKit': { fileIo: {} },
  '@kit.BasicServicesKit': { zlib: {} },
  commons: {
    AppLogger: { info: () => {}, warn: () => {}, error: () => {} },
    LOG_DOMAIN_AYAKALEAF: 0x0B00,
    utf8ToString: bytes => Buffer.from(bytes).toString('utf8'),
  },
  '../engine/ShareChannel': shareChannelMock,
  '../account/OverleafAccountService': {
    OverleafAccountService: class OverleafAccountService {},
    OverleafAccountError: class OverleafAccountError extends Error {},
  },
});
const TL = templateLibrary.TemplateLibrary;

const templateEntryText = overrides => JSON.stringify({
  schemaVersion: 1,
  templates: [Object.assign({
    id: 'thesis', title: '本科毕设', description: 'd', category: 'thesis',
    version: '1.0.0', engine: 'xelatex', entry: 'main.tex',
    zipPath: 'thesis.zip', sizeBytes: 10, sha256: 'ab'.repeat(32),
  }, overrides)],
});

await check('TemplateLibrary: 清单解析字段映射（title→name、sha256 归一小写）', () => {
  const bundles = TL.parseManifest(templateEntryText({ sha256: 'AB'.repeat(32) }));
  assert.equal(bundles.length, 1);
  assert.equal(bundles[0].id, 'thesis');
  assert.equal(bundles[0].name, '本科毕设');
  assert.equal(bundles[0].sha256, 'ab'.repeat(32));
  assert.equal(bundles[0].sizeBytes, 10);
  assert.equal(TL.findBundleIn(bundles, 'thesis'), bundles[0]);
  assert.equal(TL.findBundleIn(bundles, 'nope'), undefined);
});

await check('TemplateLibrary: 清单结构错误逐例拒绝（schema/重复/穿越/摘要/正数）', () => {
  const cases = [
    ['not json', /不是合法的 JSON/],
    [JSON.stringify({ schemaVersion: 2, templates: [] }), /结构不符合预期/],
    [JSON.stringify({ schemaVersion: 1 }), /结构不符合预期/],
    [JSON.stringify({ schemaVersion: 1, templates: [] }), /清单为空/],
    [templateEntryText({}).replace(']}', '') + `,${JSON.stringify({
      id: 'thesis', title: 'x', description: 'd', category: 'c', version: 'v',
      engine: 'e', zipPath: 'z.zip', sizeBytes: 1, sha256: 'ab'.repeat(32),
    })}]}`, /重复的模板标识/],
    [templateEntryText({ id: '../evil' }), /id 缺失或含非法字符/],
    [templateEntryText({ title: '' }), /缺少展示名称/],
    [templateEntryText({ zipPath: 'a/b.zip' }), /不含路径分隔符/],
    [templateEntryText({ sha256: 'xyz' }), /64 位十六进制/],
    [templateEntryText({ sizeBytes: 0 }), /sizeBytes 必须为正数/],
    [templateEntryText({ description: '' }), /缺少描述/],
    [templateEntryText({ category: '' }), /缺少分类/],
    [templateEntryText({ engine: '' }), /缺少编译引擎/],
  ];
  for (const [text, pattern] of cases) {
    assert.throws(() => TL.parseManifest(text), pattern);
  }
});

// ============================================================
// 7. rawfile 真实资源数据级校验
// ============================================================

/** 极简 zip 中央目录读取：只取条目名（校验 entry 存在性，不解压）。 */
function zipEntryNames(buf) {
  let eocd = -1;
  for (let i = buf.length - 22; i >= 0; i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error('zip 缺少中央目录结束记录');
  const count = buf.readUInt16LE(eocd + 10);
  let offset = buf.readUInt32LE(eocd + 16);
  const names = [];
  for (let i = 0; i < count; i++) {
    if (buf.readUInt32LE(offset) !== 0x02014b50) throw new Error('zip 中央目录损坏');
    const nameLen = buf.readUInt16LE(offset + 28);
    const extraLen = buf.readUInt16LE(offset + 30);
    const commentLen = buf.readUInt16LE(offset + 32);
    names.push(buf.slice(offset + 46, offset + 46 + nameLen).toString('utf8'));
    offset += 46 + nameLen + extraLen + commentLen;
  }
  return names;
}

await check('rawfile: 模板清单 schema 合法且逐 zip SHA256/大小/入口一致', () => {
  const manifestText = fs.readFileSync(path.join(rawfileDir, 'templates/templates-manifest.json'), 'utf8');
  const bundles = TL.parseManifest(manifestText);
  assert.deepEqual(bundles.map(bundle => bundle.id), ['thesis', 'journal', 'exam', 'contest', 'answersheet']);
  for (const bundle of bundles) {
    const bytes = fs.readFileSync(path.join(rawfileDir, 'templates', bundle.zipPath));
    assert.equal(bytes.length, bundle.sizeBytes, `${bundle.id} sizeBytes 与实际不符`);
    assert.equal(sha256Hex(bytes), bundle.sha256, `${bundle.id} SHA256 与清单不符`);
    const names = zipEntryNames(bytes);
    assert.ok(names.includes('content/' + bundle.entry), `${bundle.id} 缺少 content/${bundle.entry}`);
    assert.ok(names.some(name => name.startsWith('content/')), `${bundle.id} 缺少 content/ 树`);
  }
});

await check('rawfile: VM 引导件齐全且非空（部署链路依赖）', () => {
  for (const name of [
    'vm/agent.js', 'vm/install.sh', 'vm/ayakaleaf-nginx.sh', 'vm/nginx-overleaf.conf',
    'vm/overleaf-locations.conf', 'vm/settings.template.mjs', 'symbol-patch.js',
  ]) {
    const file = path.join(rawfileDir, name);
    assert.ok(fs.existsSync(file), `缺少引导件 ${name}`);
    assert.ok(fs.statSync(file).size > 0, `引导件为空 ${name}`);
  }
});

// ============================================================
// 8. agent.js 文件系统函数（worker 子进程 + 夹具）
// ============================================================

await check('worker: readBootstrapSettings / renderNginx / runSymbolPatch（夹具离线验证）', async () => {
  const tempBase = fs.mkdtempSync(path.join(os.tmpdir(), 'deveco', 't069-agent-'));
  const root = path.join(tempBase, 'root');
  const share = path.join(tempBase, 'share');
  const resultsPath = path.join(tempBase, 'worker-results.json');
  fs.mkdirSync(root, { recursive: true });
  fs.mkdirSync(share, { recursive: true });
  let stdout = '';
  let stderr = '';
  try {
    const child = fork(path.join(here, 'worker.cjs'), ['--root', root, '--share', share], {
      stdio: ['ignore', 'pipe', 'pipe', 'ipc'],
      env: Object.assign({}, process.env, { AYAKA_T069_RESULTS: resultsPath }),
    });
    child.stdout.on('data', chunk => { stdout += chunk; });
    child.stderr.on('data', chunk => { stderr += chunk; });
    const exitCode = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('worker 超时')), 120000);
      child.on('exit', code => { clearTimeout(timer); resolve(code); });
      child.on('error', reject);
    });
    assert.equal(exitCode, 0, 'worker 异常退出\nstderr:\n' + stderr);
    assert.ok(fs.existsSync(resultsPath), 'worker 未写回结果文件\nstderr:\n' + stderr);
    const results = JSON.parse(fs.readFileSync(resultsPath, 'utf8'));
    const failed = results.filter(result => !result.ok);
    if (failed.length > 0) {
      throw new Error('worker 内断言失败：\n' + JSON.stringify(failed, null, 2) + '\nworker 输出尾段：\n'
        + stdout.slice(-2000));
    }
    assert.ok(results.length >= 7, 'worker 子用例数量不足: ' + results.length);
  } finally {
    fs.rmSync(tempBase, { recursive: true, force: true });
  }
});

process.stdout.write('AYAKALEAF CORE PASS: ' + passed
  + ' cases; real agent.js pure functions + transpiled production .ets + rawfile data + fixture FS checks.\n');
