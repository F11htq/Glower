//! Док — островок внизу экрана, нативный, в той же программе, что панель.
//!
//! Прежде док рисовала страница рабочего стола. Стол лежит под всеми
//! окнами, и это было видно: над развёрнутым Firefox подвести курсор к
//! нижнему краю было бесполезно — до стола курсор не доходил, и док не
//! выезжал. Здесь док — поверхность над окнами.
//!
//! Ведёт он себя по-прежнему: пока открыто хоть одно окно — своё или
//! программы машины, — он прячется и не отнимает у программы низ экрана; у
//! нижнего края лежит невидимая полоска в пару точек, и стоит курсору её
//! коснуться, док выезжает.
//!
//! Что в нём: закреплённые программы, запущенные окна системы, окна
//! программ машины и корзина. О своих окнах рассказывает стол («док»), о
//! чужих мы спрашиваем агента сами.

use crate::agent::{позови, скажи};
use crate::overview;
use gtk::gio;
use gtk::glib;
use gtk::prelude::*;
use gtk_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use serde_json::{json, Value};
use std::cell::{Cell, RefCell};
use std::time::Duration;

struct Док {
    окно: gtk::Window,
    ряд: gtk::Box,
    полоска: gtk::Window,
    стол: Value,
    чужие: Vec<Value>,
    вовесь: bool,
    занят: bool,
    у_курсора: bool,
    меню_открыто: bool,
    уход: Option<glib::SourceId>,
    слепок: String,
}

thread_local! {
    static ДОК: RefCell<Option<Док>> = const { RefCell::new(None) };
    /// Насколько док показан (0 — спрятан, 1 — на месте), куда идёт, идёт ли
    static ПОКАЗ: (Cell<f64>, Cell<f64>, Cell<bool>) = const { (Cell::new(0.0), Cell::new(0.0), Cell::new(false)) };
    /// Кому сказать, что окна появились или ушли (верхней полосе)
    static О_ОКНАХ: RefCell<Option<(bool, Box<dyn Fn(bool)>)>> = const { RefCell::new(None) };
}

/// Открыты ли окна: полоса сверху темнеет, пока на столе есть программа
pub fn следи_за_окнами(дело: impl Fn(bool) + 'static) {
    О_ОКНАХ.with(|о| *о.borrow_mut() = Some((false, Box::new(дело))));
}

fn с_доком<R>(дело: impl FnOnce(&mut Док) -> R) -> Option<R> {
    ДОК.with(|д| д.borrow_mut().as_mut().map(дело))
}

/// Корзина — системная: её показывает Проводник. Нет его — просим стол
fn открой_корзину() {
    if !crate::core::запусти_команду("glower-files", &["--trash"]) {
        дело_стола("запусти", json!({ "id": "trash", "вид": "приложение" }));
    }
}

/// Курсор (или несомый файл) над доком: не прятать
fn останься() {
    с_доком(|д| {
        д.у_курсора = true;
        if let Some(у) = д.уход.take() {
            у.remove();
        }
    });
}

/// Файл несут к нижнему краю: док выезжает. Если до него так и не
/// дотянулись — через пару секунд уезжает обратно
pub fn выезжай_для_переноса() {
    останься();
    обнови_видимость();
    с_доком(|д| {
        д.уход = Some(glib::timeout_add_local_once(Duration::from_millis(2000), || {
            с_доком(|д| {
                д.уход = None;
                д.у_курсора = false;
            });
            обнови_видимость();
        }));
    });
}

/// Сколько ждать, прежде чем спрятать док, когда курсор вышел из его области.
/// Хватает, чтобы вернуть курсор, соскользнувший случайно, и чтобы пройти от
/// полоски у края до самого дока (между ними зазор в несколько точек)
const ЗАДЕРЖКА_УХОДА_МС: u64 = 700;

/// Курсор ушёл: прятать с небольшой паузой — курсор, соскользнувший с края
/// на миг, не должен прятать док, к которому человек тянулся
fn уйди_позже() {
    с_доком(|д| {
        if let Some(у) = д.уход.take() {
            у.remove();
        }
        д.уход = Some(glib::timeout_add_local_once(Duration::from_millis(ЗАДЕРЖКА_УХОДА_МС), || {
            с_доком(|д| {
                д.уход = None;
                д.у_курсора = false;
            });
            обнови_видимость();
        }));
    });
}

/// Кнопка дока принимает файлы, как панель задач Windows: бросили —
/// «бросили»; задержали над кнопкой — «задержали» (окно выходит наверх)
fn принимай_файлы(б: &gtk::Button, задержали: Option<Box<dyn Fn()>>, бросили: impl Fn(Vec<std::path::PathBuf>) -> bool + 'static, действие: gtk::gdk::DragAction) {
    use std::rc::Rc;
    б.drag_dest_set(gtk::DestDefaults::empty(), &crate::fileops::цели_переноса(), gtk::gdk::DragAction::COPY | gtk::gdk::DragAction::MOVE);
    let ждём: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let задержали: Option<Rc<dyn Fn()>> = задержали.map(Rc::from);
    {
        let ждём = ждём.clone();
        б.connect_drag_motion(move |к, ctx, _, _, время| {
            останься();
            к.style_context().add_class("drop");
            if let (Some(дело), true) = (задержали.clone(), ждём.borrow().is_none()) {
                let ждём2 = ждём.clone();
                *ждём.borrow_mut() = Some(glib::timeout_add_local_once(Duration::from_millis(700), move || {
                    ждём2.borrow_mut().take();
                    дело();
                }));
            }
            ctx.drag_status(действие, время);
            true
        });
    }
    {
        let ждём = ждём.clone();
        б.connect_drag_leave(move |к, _, _| {
            к.style_context().remove_class("drop");
            if let Some(з) = ждём.borrow_mut().take() {
                з.remove();
            }
        });
    }
    б.connect_drag_drop(|к, ctx, _, _, время| {
        к.drag_get_data(ctx, &crate::fileops::атом_ссылок(), время);
        true
    });
    б.connect_drag_data_received(move |к, ctx, _, _, данные, _, время| {
        к.style_context().remove_class("drop");
        if let Some(з) = ждём.borrow_mut().take() {
            з.remove();
        }
        let пути = crate::fileops::пути_из_ссылок(&данные.uris());
        let ok = !пути.is_empty() && бросили(пути);
        ctx.drag_finish(ok, false, время);
        уйди_позже();
    });
}

fn дело_стола(что: &str, доводы: Value) {
    let mut тело = доводы;
    тело["что"] = json!(что);
    скажи("обзор-дело", тело);
}

// ------------------------------------------------------------- поверхности

fn прозрачное(окно: &gtk::Window) {
    окно.set_decorated(false);
    окно.set_app_paintable(true);
    if let Some(в) = gtk::prelude::GtkWindowExt::screen(окно).and_then(|э| э.rgba_visual()) {
        окно.set_visual(Some(&в));
    }
}

pub fn создай() {
    // Сам док: по центру у нижнего края, над окнами
    let окно = gtk::Window::new(gtk::WindowType::Toplevel);
    прозрачное(&окно);
    окно.init_layer_shell();
    окно.set_layer(Layer::Top);
    окно.set_namespace("glower-dock");
    окно.set_anchor(Edge::Bottom, true);
    окно.set_layer_shell_margin(Edge::Bottom, 10);
    // Места не держим: окна разворачиваются до самого низа, док над ними
    окно.set_exclusive_zone(0);
    окно.set_keyboard_mode(KeyboardMode::None);
    окно.connect_draw(|о, к| {
        // Островок со скруглёнными углами — рисуем сами: окно прозрачное
        let (ш, в) = (о.allocated_width() as f64, о.allocated_height() as f64);
        let р = 18.0;
        к.set_operator(gtk::cairo::Operator::Source);
        к.set_source_rgba(0.0, 0.0, 0.0, 0.0);
        let _ = к.paint();
        к.set_operator(gtk::cairo::Operator::Over);
        к.new_sub_path();
        к.arc(ш - р, р, р, -std::f64::consts::FRAC_PI_2, 0.0);
        к.arc(ш - р, в - р, р, 0.0, std::f64::consts::FRAC_PI_2);
        к.arc(р, в - р, р, std::f64::consts::FRAC_PI_2, std::f64::consts::PI);
        к.arc(р, р, р, std::f64::consts::PI, 1.5 * std::f64::consts::PI);
        к.close_path();
        let п = 1.0 - (1.0 - ПОКАЗ.with(|п| п.0.get())).powi(3);
        к.set_source_rgba(0.08, 0.09, 0.12, if crate::theme::прозрачно() { 0.84 } else { 1.0 } * п);
        let _ = к.fill_preserve();
        к.set_source_rgba(1.0, 1.0, 1.0, 0.10 * п);
        к.set_line_width(1.0);
        let _ = к.stroke();
        glib::Propagation::Proceed
    });
    окно.style_context().add_class("dock");
    let ряд = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    ряд.set_margin_start(10);
    ряд.set_margin_end(10);
    ряд.set_margin_top(7);
    ряд.set_margin_bottom(5);
    окно.add(&ряд);
    окно.add_events(gtk::gdk::EventMask::ENTER_NOTIFY_MASK | gtk::gdk::EventMask::LEAVE_NOTIFY_MASK);
    окно.connect_enter_notify_event(|_, _| {
        с_доком(|д| {
            д.у_курсора = true;
            if let Some(у) = д.уход.take() {
                у.remove();
            }
        });
        glib::Propagation::Proceed
    });
    окно.connect_leave_notify_event(|_, с| {
        // Курсор ушёл на значок внутри дока — это не уход
        if с.detail() == gtk::gdk::NotifyType::Inferior {
            return glib::Propagation::Proceed;
        }
        уйди_позже();
        glib::Propagation::Proceed
    });
    // Пока над доком несут файл, обычных «вошёл/ушёл» нет — держим док сами
    окно.drag_dest_set(gtk::DestDefaults::empty(), &crate::fileops::цели_переноса(), gtk::gdk::DragAction::COPY | gtk::gdk::DragAction::MOVE);
    окно.connect_drag_motion(|_, _, _, _, _| {
        останься();
        false
    });
    окно.connect_drag_leave(|_, _, _| уйди_позже());

    // Полоска у нижнего края: невидимая, в пару точек, ловит курсор. Стоит по
    // центру, как сам док, и той же ширины (её подгоняет обнови_видимость):
    // курсор у края в стороне от дока его не вызывает
    let полоска = gtk::Window::new(gtk::WindowType::Toplevel);
    прозрачное(&полоска);
    полоска.init_layer_shell();
    полоска.set_layer(Layer::Top);
    полоска.set_namespace("glower-dock-edge");
    полоска.set_anchor(Edge::Bottom, true);
    полоска.set_exclusive_zone(0);
    полоска.set_keyboard_mode(KeyboardMode::None);
    полоска.set_size_request(-1, 3);
    полоска.connect_draw(|_, к| {
        к.set_operator(gtk::cairo::Operator::Source);
        к.set_source_rgba(0.0, 0.0, 0.0, 0.0);
        let _ = к.paint();
        glib::Propagation::Stop
    });
    полоска.add_events(gtk::gdk::EventMask::ENTER_NOTIFY_MASK | gtk::gdk::EventMask::LEAVE_NOTIFY_MASK);
    // Файл поднесли к нижнему краю — док выезжает, как от курсора
    полоска.drag_dest_set(gtk::DestDefaults::empty(), &crate::fileops::цели_переноса(), gtk::gdk::DragAction::COPY | gtk::gdk::DragAction::MOVE);
    полоска.connect_drag_motion(|_, _, _, _, _| {
        выезжай_для_переноса();
        false
    });
    полоска.connect_enter_notify_event(|_, _| {
        // «останься», а не просто флаг: заодно отменяет ожидающий уход
        останься();
        обнови_видимость();
        glib::Propagation::Proceed
    });
    // Курсор ушёл с полоски — вверх на док или в сторону. На док: его «вошёл»
    // отменит уход. В сторону: док спрячется после паузы. Раньше обработчика
    // тут не было, и вызванный полоской док оставался, пока курсор не зайдёт
    // на сам док и не выйдет
    полоска.connect_leave_notify_event(|_, _| {
        уйди_позже();
        glib::Propagation::Proceed
    });

    ДОК.with(|д| {
        *д.borrow_mut() = Some(Док {
            окно,
            ряд,
            полоска,
            стол: Value::Null,
            чужие: Vec::new(),
            вовесь: false,
            занят: false,
            у_курсора: false,
            меню_открыто: false,
            уход: None,
            слепок: String::new(),
        })
    });

    // Окна программ машины спрашиваем у агента сами: стол о них знает
    // только с опросом раз в три секунды, а нам хватает и двух
    опроси_чужие();
    glib::timeout_add_local(Duration::from_secs(2), || {
        опроси_чужие();
        glib::ControlFlow::Continue
    });
    перерисуй();
}

fn опроси_чужие() {
    позови("sys.windows", json!({}), |о| {
        let Ok(о) = о else { return };
        let чужие: Vec<Value> = о["list"]
            .as_array()
            .map(|с| {
                // Окна других рабочих столов скрыты — для дока их нет
                с.iter()
                    .filter(|w| w["оболочка"].as_bool() != Some(true) && w["appId"].as_str() != Some("glower-panel") && crate::core::на_этом_столе(w))
                    .cloned()
                    .collect()
            })
            .unwrap_or_default();
        let вовесь = о["вовесьЭкран"].as_bool() == Some(true);
        let менялось = с_доком(|д| {
            let было = (serde_json::to_string(&д.чужие).unwrap_or_default(), д.вовесь);
            д.чужие = чужие;
            д.вовесь = вовесь;
            было != (serde_json::to_string(&д.чужие).unwrap_or_default(), д.вовесь)
        });
        if менялось == Some(true) {
            перерисуй();
        }
    });
}

/// Стол рассказал о своих программах и окнах.
pub fn данные(что: &Value) {
    с_доком(|д| д.стол = что.clone());
    перерисуй();
}

/// Стол занят целиком — мастером, приветствием: дока не видно вовсе.
pub fn занят(да: bool) {
    с_доком(|д| д.занят = да);
    обнови_видимость();
}

fn обнови_видимость() {
    let Some((окно, полоска, видно, ловить)) = с_доком(|д| {
        let своих = д.стол["окон"].as_u64().unwrap_or(0) > 0;
        let чужих = д.чужие.iter().any(|w| w["состояние"]["свёрнуто"].as_bool() != Some(true));
        let можно = !д.занят && !д.вовесь;
        let видно = можно && (!(своих || чужих) || д.у_курсора || д.меню_открыто);
        let есть = своих || чужих;
        О_ОКНАХ.with(|о| {
            if let Some((было, дело)) = о.borrow_mut().as_mut() {
                if *было != есть {
                    *было = есть;
                    дело(есть);
                }
            }
        });
        // Полоска нужна, пока дока может не быть (есть окна): она и показывает
        // его, и замечает, что курсор ушёл. Раньше её убирали, когда док
        // показан, и тогда «ушёл» было слушать некому
        (д.окно.clone(), д.полоска.clone(), видно, можно && есть)
    }) else {
        return;
    };
    // Область у края — ровно по ширине дока; растёт и сжимается с ним
    полоска.set_size_request(окно.preferred_width().1.max(1), 3);
    покажи(&окно, видно);
    if ловить {
        полоска.show_all();
    } else {
        полоска.hide();
    }
}

/// Док выезжает снизу и проявляется, уезжает — тает: за пятую долю
/// секунды, как прежний страничный. Рывком появляться он не должен
fn покажи(окно: &gtk::Window, видно: bool) {
    let цель = if видно { 1.0 } else { 0.0 };
    ПОКАЗ.with(|п| п.1.set(цель));
    if видно && !окно.is_visible() {
        применить_показ(окно, ПОКАЗ.with(|п| п.0.get()));
        окно.show_all();
    }
    if ПОКАЗ.with(|п| п.2.replace(true)) {
        return;
    }
    let окно = окно.clone();
    glib::timeout_add_local(Duration::from_millis(16), move || {
        let (сейчас, цель) = ПОКАЗ.with(|п| (п.0.get(), п.1.get()));
        let новое = сейчас + (цель - сейчас).clamp(-0.09, 0.09);
        ПОКАЗ.with(|п| п.0.set(новое));
        применить_показ(&окно, новое);
        if (цель - новое).abs() > 1e-3 {
            return glib::ControlFlow::Continue;
        }
        ПОКАЗ.with(|п| п.2.set(false));
        if цель == 0.0 {
            окно.hide();
        }
        glib::ControlFlow::Break
    });
}

fn применить_показ(окно: &gtk::Window, п: f64) {
    // Плавно, а не по прямой: в конце замедляется
    let плавно = 1.0 - (1.0 - п).powi(3);
    окно.set_layer_shell_margin(Edge::Bottom, (10.0 - (1.0 - плавно) * 28.0).round() as i32);
    if let Some(р) = окно.child() {
        р.set_opacity(плавно);
    }
    окно.queue_draw();
}

// ------------------------------------------------------------- значки

/// Значок окна программы машины: ярлык с тем же именем, затем значок из
/// темы по имени окна (у многих программ они совпадают), затем наш знак.
/// Программы системы на Rust: имя окна → программа страницы и её знак.
/// Их окна — настоящие, но для человека это тот же Блокнот, что закреплён
/// в доке: точка под его значком, а не ещё одно безликое окно рядом.
fn родное(app_id: &str) -> Option<(&'static str, &'static str, &'static str)> {
    // Свои программы — это окна с именами из списка ядра: glower-notepad,
    // glower-paint и остальные
    crate::core::НАШИ.iter().find(|н| !н.окно.is_empty() && н.окно == app_id).map(|н| (н.id, н.знак, н.фон))
}

/// Окно наверх (свёрнутое — достать), не сворачивая его
fn к_окну(w: &Value) {
    let действие = if w["состояние"]["свёрнуто"].as_bool() == Some(true) { "restore" } else { "focus" };
    позови("sys.window", json!({ "action": действие, "appId": w["appId"], "title": w["title"] }), |_| {
        glib::timeout_add_local_once(Duration::from_millis(250), опроси_чужие);
    });
}

/// Переключить настоящее окно, как в любой панели задач: в работе —
/// свернуть, свёрнутое — достать, иначе — перейти к нему.
fn переключи_окно(w: &Value) {
    let с = &w["состояние"];
    let действие = if с["свёрнуто"].as_bool() == Some(true) {
        "restore"
    } else if с["активно"].as_bool() == Some(true) {
        "minimize"
    } else {
        "focus"
    };
    позови("sys.window", json!({ "action": действие, "appId": w["appId"], "title": w["title"] }), |_| {
        glib::timeout_add_local_once(Duration::from_millis(250), опроси_чужие);
    });
}

fn значок_чужого(app_id: &str) -> gtk::Widget {
    if let Some((_, знак, фон)) = родное(app_id) {
        return overview::наш_значок(знак, фон);
    }
    let нижнее = app_id.to_lowercase();
    for имя in [format!("{app_id}.desktop"), format!("{нижнее}.desktop")] {
        if let Some(ярлык) = gio::DesktopAppInfo::new(&имя) {
            if let Some(з) = ярлык.icon() {
                let к = gtk::Image::from_gicon(&з, gtk::IconSize::Dnd);
                к.set_pixel_size(36);
                return к.upcast();
            }
        }
    }
    if let Some(тема) = gtk::IconTheme::default() {
        for имя in [app_id, нижнее.as_str()] {
            if !имя.is_empty() && тема.has_icon(имя) {
                let к = gtk::Image::from_icon_name(Some(имя), gtk::IconSize::Dnd);
                к.set_pixel_size(36);
                return к.upcast();
            }
        }
    }
    overview::наш_значок("▢", "rgba(255,255,255,0.12)")
}

/// Кнопка дока: значок и точка под ним, если программа запущена.
fn кнопка(значок: gtk::Widget, подсказка: &str, запущена: bool, в_работе: bool) -> gtk::Button {
    let б = gtk::Button::new();
    б.style_context().add_class("dock-item");
    if в_работе {
        б.style_context().add_class("active");
    }
    let столбик = gtk::Box::new(gtk::Orientation::Vertical, 3);
    значок.set_halign(gtk::Align::Center);
    значок.style_context().add_class("dock-ico");
    столбик.add(&значок);
    let точка = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    точка.set_halign(gtk::Align::Center);
    точка.set_size_request(5, 5);
    точка.style_context().add_class(if запущена { "dot" } else { "no-dot" });
    столбик.add(&точка);
    б.add(&столбик);
    б.set_tooltip_text(Some(подсказка));
    б
}

fn меню(пункты: Vec<(String, Box<dyn Fn()>)>, кнопка: &gtk::Button, событие: &gtk::gdk::EventButton) {
    let меню = gtk::Menu::new();
    for (текст, дело) in пункты {
        let п = crate::apps::пункт_меню(&текст);
        п.connect_activate(move |_| дело());
        меню.append(&п);
    }
    меню.show_all();
    // Пока открыто меню, док не прячем: иначе оно повисло бы в пустоте
    с_доком(|д| д.меню_открыто = true);
    меню.connect_deactivate(|_| {
        // Пока меню держало курсор, ухода с дока мы не слышали — сбрасываем
        // сами. Если курсор и правда над доком, GTK, отпуская его, пришлёт
        // «вход» заново, и док останется
        с_доком(|д| {
            д.меню_открыто = false;
            д.у_курсора = false;
        });
        glib::timeout_add_local_once(Duration::from_millis(300), обнови_видимость);
    });
    let событие: &gtk::gdk::Event = событие;
    меню.popup_at_widget(кнопка, gtk::gdk::Gravity::North, gtk::gdk::Gravity::South, Some(событие));
}

fn по_правой<F>(б: &gtk::Button, дело: F)
where
    F: Fn(&gtk::Button, &gtk::gdk::EventButton) + 'static,
{
    б.connect_button_press_event(move |к, с| {
        if с.button() == 3 {
            дело(к, с);
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
}

fn черта(ряд: &gtk::Box) {
    let ч = gtk::Separator::new(gtk::Orientation::Vertical);
    ч.style_context().add_class("dock-sep");
    ряд.add(&ч);
}

// ------------------------------------------------------------- рисование

fn перерисуй() {
    let Some((ряд, стол, чужие, слепок_был)) =
        с_доком(|д| (д.ряд.clone(), д.стол.clone(), д.чужие.clone(), д.слепок.clone()))
    else {
        return;
    };
    // Перерисовываем, только если что-то изменилось: опрос раз в две
    // секунды не должен заново собирать док каждый раз
    let слепок = format!("{}|{}", стол, serde_json::to_string(&чужие).unwrap_or_default());
    if слепок != слепок_был {
        с_доком(|д| д.слепок = слепок);
        for р in ряд.children() {
            ряд.remove(&р);
        }
        let запущены: Vec<String> = стол["запущены"]
            .as_array()
            .map(|с| с.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let активное = стол["активное"].as_str().unwrap_or("").to_string();
        let закреплены = стол["закреплены"].as_array().cloned().unwrap_or_default();
        let ids: Vec<String> = закреплены.iter().filter_map(|п| п["id"].as_str().map(String::from)).collect();

        // Окна программ системы на Rust — по программе страницы
        let родные_для = |id: &str| -> Vec<Value> {
            чужие.iter().filter(|w| w["appId"].as_str().and_then(родное).is_some_and(|(р, ..)| р == id)).cloned().collect()
        };
        // Закреплённые программы системы
        for п in &закреплены {
            let id = п["id"].as_str().unwrap_or("");
            добавь_своё(&ряд, п, true, &запущены, &активное, родные_для(id));
        }
        // Запущенные, но не закреплённые
        let лишние: Vec<Value> = стол["сведения"]
            .as_array()
            .map(|с| {
                с.iter()
                    .filter(|п| п["id"].as_str().is_some_and(|id| !ids.iter().any(|x| x == id)))
                    .cloned()
                    .collect()
            })
            .unwrap_or_default();
        // Окна программ машины. Родные, чей значок уже стоит выше, второй
        // раз не показываем
        let показаны: Vec<String> = ids.iter().cloned().chain(лишние.iter().filter_map(|п| п["id"].as_str().map(String::from))).collect();
        let свои_окна: Vec<&Value> = чужие
            .iter()
            .filter(|w| !w["appId"].as_str().and_then(родное).is_some_and(|(р, ..)| показаны.iter().any(|x| x == р)))
            .collect();
        if !лишние.is_empty() || !свои_окна.is_empty() {
            черта(&ряд);
        }
        for п in &лишние {
            let id = п["id"].as_str().unwrap_or("");
            добавь_своё(&ряд, п, false, &запущены, &активное, родные_для(id));
        }
        for w in свои_окна {
            добавь_чужое(&ряд, w);
        }
        черта(&ряд);
        let корзина = кнопка(overview::наш_значок("🗑️", "rgba(255,255,255,0.10)"), "Корзина", false, false);
        корзина.connect_clicked(|_| открой_корзину());
        // Бросили на корзину — в корзину, как в Windows
        принимай_файлы(
            &корзина,
            None,
            |пути| {
                let беды = crate::fileops::в_корзину(&пути);
                if !беды.is_empty() {
                    crate::notify::покажи("Не всё удалось", &беды.join("\n"), "⚠️");
                }
                true
            },
            gtk::gdk::DragAction::MOVE,
        );
        по_правой(&корзина, |к, с| {
            меню(
                vec![
                    ("Открыть корзину".into(), Box::new(открой_корзину)),
                    ("Очистить корзину".into(), Box::new(|| дело_стола("очисти-корзину", json!({})))),
                ],
                к,
                с,
            )
        });
        ряд.add(&корзина);
        ряд.show_all();
    }
    обнови_видимость();
}

fn добавь_своё(ряд: &gtk::Box, п: &Value, закреплена: bool, запущены: &[String], активное: &str, родные: Vec<Value>) {
    let id = п["id"].as_str().unwrap_or("").to_string();
    if id.is_empty() {
        return;
    }
    let имя = п["имя"].as_str().unwrap_or(&id).to_string();
    let на_странице = запущены.iter().any(|x| x == &id);
    let идёт = на_странице || !родные.is_empty();
    let в_работе = (на_странице && активное == id)
        || родные.iter().any(|w| w["состояние"]["активно"].as_bool() == Some(true));
    let б = кнопка(
        overview::наш_значок(п["знак"].as_str().unwrap_or(""), п["фон"].as_str().unwrap_or("")),
        &имя,
        идёт,
        в_работе,
    );
    {
        let id = id.clone();
        let первое = (!на_странице).then(|| родные.first().cloned()).flatten();
        // Как и прежде: не запущена — открыть, единственное окно в работе —
        // свернуть, иначе — показать. Окно на странице решает стол
        // (Shell.launch), настоящее окно — мы, как любое окно машины
        б.connect_clicked(move |_| match &первое {
            Some(w) => переключи_окно(w),
            None => дело_стола("запусти", json!({ "id": id, "вид": "приложение" })),
        });
    }
    {
        // Файлы на значок — открыть ими; задержали над запущенной —
        // её окно выходит наверх, чтобы бросить прямо в него
        let окно = родные.first().cloned();
        let id2 = id.clone();
        принимай_файлы(
            &б,
            окно.map(|w| Box::new(move || к_окну(&w)) as Box<dyn Fn()>),
            move |пути| crate::core::открой_файлы_программой(&id2, "приложение", &пути),
            gtk::gdk::DragAction::COPY,
        );
    }
    по_правой(&б, move |к, с| {
        let mut пункты: Vec<(String, Box<dyn Fn()>)> = Vec::new();
        let i1 = id.clone();
        пункты.push(("Открыть".into(), Box::new(move || дело_стола("запусти", json!({ "id": i1, "вид": "приложение" })))));
        if идёт {
            let i2 = id.clone();
            let родные = родные.clone();
            пункты.push((
                "Закрыть все окна".into(),
                Box::new(move || {
                    дело_стола("закрой-все", json!({ "id": i2 }));
                    for w in &родные {
                        позови("sys.window", json!({ "action": "close", "appId": w["appId"], "title": w["title"] }), |_| {});
                    }
                }),
            ));
        }
        let i3 = id.clone();
        пункты.push((
            if закреплена { "Убрать из дока" } else { "Закрепить в доке" }.into(),
            Box::new(move || дело_стола("док", json!({ "id": i3, "вид": "приложение" }))),
        ));
        меню(пункты, к, с);
    });
    ряд.add(&б);
}

fn добавь_чужое(ряд: &gtk::Box, w: &Value) {
    let app_id = w["appId"].as_str().unwrap_or("").to_string();
    let заголовок = w["title"].as_str().unwrap_or("").to_string();
    let с = &w["состояние"];
    let свёрнуто = с["свёрнуто"].as_bool() == Some(true);
    let активно = с["активно"].as_bool() == Some(true);
    let подпись = if заголовок.is_empty() { app_id.clone() } else { заголовок.clone() };
    let б = кнопка(значок_чужого(&app_id), &подпись, true, активно);
    if свёрнуто {
        б.style_context().add_class("minimized");
    }
    {
        let (app_id, заголовок) = (app_id.clone(), заголовок.clone());
        // Как в любой панели задач: в работе — свернуть, свёрнутое —
        // достать, иначе — переключиться
        б.connect_clicked(move |_| {
            let действие = if свёрнуто { "restore" } else if активно { "minimize" } else { "focus" };
            позови("sys.window", json!({ "action": действие, "appId": app_id, "title": заголовок }), |_| {
                glib::timeout_add_local_once(Duration::from_millis(250), опроси_чужие);
            });
        });
    }
    {
        let w2 = w.clone();
        let app_id2 = app_id.clone();
        принимай_файлы(
            &б,
            Some(Box::new(move || к_окну(&w2))),
            move |пути| crate::core::открой_файлы_программой(&app_id2, "машина", &пути),
            gtk::gdk::DragAction::COPY,
        );
    }
    по_правой(&б, move |к, с| {
        let (окно_id, окно_имя) = (app_id.clone(), заголовок.clone());
        меню(
            vec![(
                "Закрыть окно".into(),
                Box::new(move || {
                    позови("sys.window", json!({ "action": "close", "appId": окно_id, "title": окно_имя }), |_| {
                        glib::timeout_add_local_once(Duration::from_millis(300), опроси_чужие);
                    })
                }),
            )],
            к,
            с,
        )
    });
    ряд.add(&б);
}
