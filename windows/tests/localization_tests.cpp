#include "core/localization.hpp"
#include "tests/interface_text_rules.hpp"
#include <array>
#include <iostream>
#include <stdexcept>
#include <utility>
#include <vector>
using namespace endfield::core;
namespace {
unsigned checks{};void check(bool value,const char*why){++checks;if(!value)throw std::runtime_error(why);}
Language resolve(std::initializer_list<std::string_view>ids){return resolveLanguage({ids.begin(),ids.size()});}
}
int main(){try{
    check(resolve({"fr-FR","ja-JP"})==Language::japanese,"First supported preference wins");
    check(resolve({"zh_Hans_TW"})==Language::simplifiedChinese,"Explicit simplified script beats region");
    check(resolve({"ZH-hant-CN"})==Language::traditionalChinese,"Explicit traditional script beats region");
    for(auto id:{"zh-TW","zh-HK","zh-MO"})check(resolve({id})==Language::traditionalChinese,"Traditional region mapping");
    check(resolve({"ko-KR"})==Language::korean&&resolve({"en-US","ko-KR"})==Language::english,"Korean and English preferences");
    check(resolve({"fr","de"})==Language::english,"Unsupported system language falls back to English");
    for(unsigned n=0;n<6;++n)check(languageFromSetting(languageSetting(static_cast<Language>(n)))==static_cast<Language>(n),"Preserve original saved language setting");
    check(!languageFromSetting("zh-cn"),"Do not rewrite unknown saved preferences silently");
    const std::array<std::string_view,2>args{"{1} %s","名字"};
    check(renderTranslation("{1} · {0} · {1}",args)=="名字 · {1} %s · 名字","Inserted placeholders are never rescanned");
    check(!renderTranslation("{0}",args)&&!renderTranslation("{2}",args),"Reject missing and out-of-range arguments");
    check(!renderTranslation("{999999999999999999999999999}",args),"Reject overflowing placeholder index");
    check(renderTranslation("{x} {01}",args)==std::nullopt,"Missing zero index stays an error");
    check(renderTranslation("{x} {} {-1}",{})=="{x} {} {-1}","Non-numeric braces remain literal");
    // Mac 1.3.2 (5bca47c) + Level HUD (229da501) + desktop bar hint (a5e8ddf0) + Boot log / Low Power choices (413338c3)
    // + Clipboard history size (de76d32c) + Pointer (59413264) + TODO note text size (0e14a7f9)
    // + Open the HUD at launch (28b619af) + Fill cover (af4924dc) + Folder shortcuts (6a45e87a).
    // File Explorer icon is Windows-only and stays out of the shared catalog.
    const auto catalog=translationCatalog();check(catalog.size()==1514,"Full pinned five-language catalog");
    using Row=std::array<std::string_view,5>;
    const auto five=[&](const Row&r,const char*why){const auto*e=translationEntry(r[0],r[1]);check(e&&e->traditionalChinese==r[2]&&e->japanese==r[3]&&e->korean==r[4],why);};
    for(const auto&r:std::array<Row,6>{{
        {"Recording mode","录制模式","錄製模式","録画モード","녹화 모드"},
        {"Don't display","不显示","不顯示","表示しない","표시 안 함"},
        {"Are you sure you want to disable the Shipwide Defense System?","是否关闭全舰防御系统？","是否關閉全艦防禦系統？","全艦防衛システムを停止しますか？","전함 방어 시스템을 종료하시겠습니까?"},
        {"Remove {0}?","删除{0}？","刪除{0}？","{0}を削除しますか？","{0}을(를) 삭제할까요?"},
        {"Remove {0}?","移除 {0}？","移除 {0}？","{0}を削除しますか？","{0}을(를) 제거할까요?"},
        {"Delete this document?","删除此文档？","刪除此文件？","この文書を削除しますか？","이 문서를 삭제할까요?"}}})five(r,"Redesign pair in all five languages");
    five({"Add Folder","添加文件夹","新增資料夾","フォルダを追加","폴더 추가"},"Add Folder in all five languages");
    five({"Choose one app or folder","请选择一个应用或文件夹","請選擇一個應用程式或資料夾","アプリまたはフォルダを1つ選択してください","앱 또는 폴더를 하나 선택하세요"},"Single shortcut selection in all five languages");
    five({"Volume on the rim","外环调节音量","外環調節音量","外周リングで音量を調整","외곽 링으로 음량 조절"},"Volume on the rim");
    five({"Brightness on the rim","外环调节亮度","外環調節亮度","外周リングで明るさを調整","외곽 링으로 밝기 조절"},"Brightness on the rim");
    five({"Level HUD","界面回正","介面回正","HUDの傾きを補正","HUD 기울기 보정"},"Level HUD in all five languages");
    five({"Choose another reading to show the bar","请选择其他显示数据以显示电池条","請選擇其他顯示資料以顯示電池條","バーを表示するには別の表示データを選んでください","막대를 표시하려면 다른 표시 데이터를 선택하세요"},"No-battery bar hint in all five languages");
    five({"Boot log","启动日志","啟動日誌","起動ログ","부팅 로그"},"Boot log in all five languages");
    five({"Daily","每日","每日","毎日","매일"},"Daily in all five languages");
    five({"Every open","每次打开","每次開啟","開くたび","열 때마다"},"Every open in all five languages");
    five({"Clipboard history size","剪贴板记录条数","剪貼簿記錄筆數","クリップボード履歴の件数","클립보드 기록 개수"},"Clipboard history size in all five languages");
    five({"Pointer","鼠标指针","滑鼠指標","ポインタ","포인터"},"Pointer in all five languages");
    five({"TODO note text size","待办便笺字号","待辦便箋字級","チェックリストの文字サイズ","할 일 메모 글자 크기"},"TODO note text size in all five languages");
    five({"Open the HUD at launch","启动时打开界面","啟動時開啟介面","起動時にHUDを開く","실행 시 HUD 열기"},"Open the HUD at launch in all five languages");
    five({"On battery","使用电池时","使用電池時","バッテリー駆動時","배터리 사용 시"},"On battery choice in all five languages");
    check(!translationEntry("Daily boot log","每日启动日志"),"Retired Daily boot log row is gone");
    const std::array<std::string_view,1>item{"A"};
    check(localized("Shelf cleared, {0} items","暂存架已清空，共 {0} 项",Language::japanese,item)=="シェルフを消去（A件）"&&
        localized("Clock style {0}","时钟样式 {0}",Language::korean,item)=="시계 스타일 A","Redesign placeholders render once");
    check(localized("Operation","作战",Language::traditionalChinese)=="作戰" &&
          localized("Follow Theme","跟随主题",Language::japanese)=="テーマに連動","Localized map controls");
    // Same English as a core pair, different Simplified Chinese (LocalizationCatalogRedesign.swift): both rows stay
    // and each resolves by its own pair, never by English alone.
    for(const auto&[english,redesign,redesignHant,core,coreHant]:std::array<Row,14>{{
        {"System","系统设置","系統設定","系统","系統"},{"Check","检查","檢查","勾选","勾選"},{"Up to date","已是最新","已是最新","已是最新版本","已是最新版本"},
        {"Battery","电池状态","電池狀態","电池","電池"},{"Temperature","温度","溫度","色温","色溫"},{"Copied","已复制到剪贴板","已複製到剪貼簿","已复制","已複製"},
        {"Power connected","电源已连接","電源已連接","已连接电源","已連接電源"},{"Battery unavailable","电池不可用","電池無法使用","电量不可用","電量不可用"},
        {"Levels","等级","等級","色阶","色階"},{"Reading","阅读","閱讀","显示数据","顯示資料"},{"Projection","投影已打开","投影已開啟","投影","投影"},
        {"Clear all","全部清除","全部清除","清空","清空"},{"Storage","存储空间","儲存空間","存储","儲存"},
        {"On battery","使用电池时","使用電池時","使用电池","使用電池"}}}){
        const auto*a=translationEntry(english,redesign);const auto*b=translationEntry(english,core);
        check(a&&b&&a!=b&&a->traditionalChinese==redesignHant&&b->traditionalChinese==coreHant,"Shared English keeps both contextual pairs");
    }
    // Windows-kept v1.2.0 pairs beside the Mac 1.3.0 pair that replaced them on the Mac.
    five({"Mainland China","国服","中國伺服器","中国サーバー","중국 서버"},"Mac 1.3.0 region title (MODS-850)");
    // The shared media picker: Notes' Mac 1.3.0 title and button; the v1.2.0 title is gone (LIB-L4).
    five({"Add image/video notes","添加图片/视频便笺","新增圖片／影片便箋","画像/動画メモを追加","이미지/동영상 메모 추가"},"Notes media picker title");
    five({"Add media","添加媒体","新增媒體","メディアを追加","미디어 추가"},"Notes media picker button");check(!translationEntry("Add image/video","添加图片/视频"),"Pruned picker title is gone");
    // Settings > Hotkeys registration status (GlobalShortcutController.statusDescription, LIB-L13): the Mac row with
    // the notification area for the menu bar, in every language.
    const std::array<std::string_view,1>chord{"Ctrl + `"};
    check(renderTranslation(translated(summonShortcutUnavailable,Language::korean),chord)=="Ctrl + ` 사용 불가 또는 이미 사용 중입니다. 알림 영역에서 여세요"&&
        renderTranslation(translated(summonShortcutUnavailable,Language::system),chord)=="Ctrl + ` is unavailable or in use. Open from the notification area"&&
        !translationEntry(summonShortcutUnavailable.english,summonShortcutUnavailable.simplifiedChinese),"Hotkey status names the notification area");
    for(unsigned n=0;n<6;++n)check(renderTranslation(translated(summonShortcutUnavailable,static_cast<Language>(n)),chord).has_value(),"Hotkey status renders its chord in every language");
    // The redesigned minigame, Reader and Archive call the Mac 1.3.0 pairs only.
    five({"Score","计分","計分","スコア","점수"},"Redesign minigame pair");
    check(!translationEntry("Score","得分")&&!translationEntry("Reading","阅读设置")&&!translationEntry("Delete this document?","删除此档案？"),"Dropped kept pairs are gone");
    // The two translations Mac 1.3.0 changed in place (Media Assembly tabs); the singular keeps ステッカー.
    check(localized("Filters","滤镜",Language::japanese)=="フィルタ"&&localized("Stickers","贴纸",Language::japanese)=="スタンプ"&&
        localized("Sticker","贴纸",Language::japanese)=="ステッカー","Mac 1.3.0 Japanese tab titles");
    check(!translationEntry("Add frame","添加边框")&&!translationEntry("Document created","已新建档案"),"Pruned pairs without a Windows caller are gone");
    check(localized("Add frame","添加边框",Language::simplifiedChinese)=="添加边框"&&localized("Add frame","添加边框",Language::korean)=="Add frame"&&
        localized("Add frame","添加边框",Language::japanese)=="Add frame","Uncatalogued pair: Simplified source for zh-Hans, English for ja/ko");
#ifdef EHUD_EXPECT_HANS_HANT
    // L10n.text: zh-Hant shows the rendered Simplified text through Hans-Hant (LIB-L1). Expected values are
    // Foundation's StringTransform("Hans-Hant") on macOS for the same strings; repeated calls hit the cache.
    const std::array<std::string_view,1>place{"后台"};
    for(unsigned n=0;n<2;++n)check(hansToHant("添加边框")=="添加邊框"&&hansToHant("发现 后台 只 干 云")=="發現 後台 只 乾 雲"&&
        localized("Add frame","添加边框",Language::traditionalChinese)=="添加邊框"&&
        localized("Synthetic {0} files","无法打开所选{0}",Language::traditionalChinese,place)=="無法打開所選後台","Uncatalogued zh-Hant pair is transliterated");
    check(hansToHant("")==""&&hansToHant("EndfieldHUD 1.3")=="EndfieldHUD 1.3","Hans-Hant keeps empty and Latin text");
#else
    check(localized("Add frame","添加边框",Language::traditionalChinese)=="添加边框"&&!hansToHant("添加边框"),"Without ICU the Simplified text stands");
#endif
    // A catalogued pair keeps its own Traditional row, never a transliteration.
    check(localized("Add images","添加图片",Language::traditionalChinese)=="新增圖片","Catalogued zh-Hant row wins");
    for(const auto&e:catalog){
        check(translationEntry(e.english,e.simplifiedChinese)==&e,"Lookup preserves contextual source pair");
        std::size_t count{};for(std::size_t p=0;p<e.english.size();++p)if(e.english[p]=='{'&&p+1<e.english.size()&&e.english[p+1]>='0'&&e.english[p+1]<='9'){
            std::size_t n{},q=p+1;while(q<e.english.size()&&e.english[q]>='0'&&e.english[q]<='9')n=n*10+e.english[q++]-'0';if(q<e.english.size()&&e.english[q]=='}')count=std::max(count,n+1);
        }
        std::vector<std::string_view>values(count,"用户 {99} %s");
        const std::array originals{e.english,e.simplifiedChinese,e.traditionalChinese,e.japanese,e.korean};
        for(unsigned n=0;n<5;++n){const auto expected=renderTranslation(originals[n],values);check(expected.has_value(),"Original catalog has complete argument coverage");check(localized(e.english,e.simplifiedChinese,static_cast<Language>(n+1),values)==*expected,"Every original translation round-trips");}
    }
    // Interface text keeps no final full stop and no middle dot between phrases in any language (Mac 0b94c8e,
    // ec418d5): every catalog row and every Windows-only row.
    for(const auto&e:catalog)for(const auto t:{e.english,e.simplifiedChinese,e.traditionalChinese,e.japanese,e.korean})
        check(endfield::tests::followsInterfaceTextRules(t),"Catalog rows have no final full stop and no dot separator");
    for(const auto*row:{&chooseInFileExplorer,&filePickerBusy,&selectedFilesUnopened,&imageFilesFilter,&summonShortcutUnavailable})
        for(const auto t:{row->english,row->simplifiedChinese,row->traditionalChinese,row->japanese,row->korean})
            check(endfield::tests::followsInterfaceTextRules(t),"Windows-only rows have no final full stop and no dot separator");
    // The rules themselves: stops in three scripts, an ellipsis, the dot characters, and the katakana name dot.
    check(endfield::tests::endsWithFullStop("Done.")&&endfield::tests::endsWithFullStop("完成。")&&endfield::tests::endsWithFullStop("完了．")&&
        !endfield::tests::endsWithFullStop("Wait...")&&!endfield::tests::endsWithFullStop("Wait…")&&!endfield::tests::endsWithFullStop(".")&&
        !endfield::tests::endsWithFullStop("v1.3"),"The final full stop rule");
    check(endfield::tests::hasDotSeparator("A \u00B7 B")&&endfield::tests::hasDotSeparator("A\u2022")&&endfield::tests::hasDotSeparator("\u2027")&&
        endfield::tests::hasDotSeparator("\uFF65")&&endfield::tests::hasDotSeparator("\u753B\u50CF\u30FB\u52D5\u753B")&&
        endfield::tests::hasDotSeparator("\u30EC\u30E0\u30FB")&&endfield::tests::hasDotSeparator("\u30FB\u30EC")&&
        endfield::tests::hasDotSeparator("\u30EC\u30FB\u30FB\u30EC")&&
        !endfield::tests::hasDotSeparator("\u30EC\u30E0\u30FB\u30D3\u30EA\u30C8\u30F3")&&!endfield::tests::hasDotSeparator("A / B"),"The dot separator rule");
    // ec418d5: the Japanese dot separators became "/" or "、"; the katakana names keep their dot.
    for(const auto&r:std::array<Row,6>{{
        {"Choose a PDF, EPUB or TXT book","请选择 PDF、EPUB 或 TXT 书籍","請選擇 PDF、EPUB 或 TXT 書籍","PDF、EPUB、TXTの書籍を選択してください","PDF, EPUB 또는 TXT 책을 선택하세요"},
        {"Image/Video","图片/视频","圖片／影片","画像/動画","이미지/동영상"},
        {"IMAGE/VIDEO","图片/视频","圖片／影片","画像/動画","이미지/동영상"},
        {"BUG Report/Suggestions","BUG报告及反馈","BUG回報及意見回饋","バグ報告/ご意見","버그 신고 및 제안"},
        {"Rhodes Island","罗德岛","羅德島","\u30ED\u30C9\u30B9\u30FB\u30A2\u30A4\u30E9\u30F3\u30C9","로도스 아일랜드"},
        {"Rim Billiton","雷姆必拓","雷姆必拓","\u30EC\u30E0\u30FB\u30D3\u30EA\u30C8\u30F3","림 빌리턴"}}})five(r,"Japanese separators without a dot, katakana names with theirs");
    // The rows the Mac removed with their dots (ec418d5) and with the headset refusal (1874456) are gone.
    for(const auto&[english,simplified]:std::array<std::pair<std::string_view,std::string_view>,12>{{
        {"No internal battery \u00B7 Preview available","无内置电池 \u00B7 可预览效果"},{"Image \u00B7 ","图片 \u00B7 "},
        {"{0} / {1} items \u00B7 Click to copy","{0} / {1} 项 \u00B7 点击复制"},{" \u00B7 Pinned"," \u00B7 已固定"},
        {"{0} selected \u00B7 Drag to copy","已选 {0} 项 \u00B7 拖出以复制"},{"{0} items \u00B7 Shift-click to select","{0} 项 \u00B7 Shift 点击多选"},
        {"Disconnected \u00B7 using pointer display","未连接 \u00B7 暂用鼠标所在显示器"},{"Press up to 3 keys \u00B7 Esc to cancel","最多同时按 3 个键 \u00B7 Esc 取消"},
        {"Check failed \u2014 retry","检查失败 \u00B7 重试"},{" \u00B7 Not adjustable on this device"," \u00B7 此设备不支持调整"},{" \u00B7 Output"," \u00B7 输出"},
        {"App volume needs an output device without a microphone or other input","应用音量需要不带麦克风或其他输入的输出设备"}}})
        check(!translationEntry(english,simplified),"Rows removed with their dot separators are gone");
    // The Windows-only File Explorer chooser row (Media Assembly, Reader, Archive, Notes, Projection).
    for(unsigned n=0;n<6;++n){const auto label=translated(chooseInFileExplorer,static_cast<Language>(n));check(!label.empty()&&label.find("Finder")==std::string_view::npos,"The chooser names File Explorer");}
    check(translated(chooseInFileExplorer,Language::simplifiedChinese)=="从文件资源管理器选择"&&translated(chooseInFileExplorer,Language::traditionalChinese)=="從檔案總管選擇"&&
        translated(chooseInFileExplorer,Language::japanese)=="エクスプローラーで選択"&&translated(chooseInFileExplorer,Language::korean)=="파일 탐색기에서 선택"&&
        translated(chooseInFileExplorer,Language::english)=="Choose in File Explorer","File Explorer label uses the Windows shell product name per language");
    // Windows-only shared rows (file dialog notices and filter): five non-empty languages, English for System.
    for(const auto*row:{&filePickerBusy,&selectedFilesUnopened,&imageFilesFilter,&fileExplorerIcon}){
        for(unsigned n=0;n<6;++n)check(!translated(*row,static_cast<Language>(n)).empty(),"Windows-only row in every language");
        check(translated(*row,Language::system)==row->english&&!translationEntry(row->english,row->simplifiedChinese),"Windows-only rows stay out of the Mac catalog");}
    check(translated(filePickerBusy,Language::korean)=="파일 선택기가 사용 중입니다"&&translated(imageFilesFilter,Language::japanese)=="画像"&&
        translated(selectedFilesUnopened,Language::traditionalChinese)=="無法開啟所選檔案","Windows-only picker rows use the catalog's terms");
    check(localized("No music playing","No music playing",Language::japanese)=="No music playing","Keep source's fixed English music status");
    std::cout<<"Original localization: "<<checks<<" checks passed\n";return 0;
}catch(const std::exception&e){std::cerr<<"Localization failed after "<<checks<<": "<<e.what()<<'\n';return 1;}}
