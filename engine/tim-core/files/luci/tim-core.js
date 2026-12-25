'use strict';
'require view';
'require form';
'require fs';
'require ui';
'require uci';
'require poll';
'require dom';
'require tools.widgets as widgets';

// Страница tim-core в LuCI. Часть проекта tim-routers, лицензия GPL-3.0-or-later.

var BIN = '/usr/bin/podkop';

var LISTS = [ 'russia_inside', 'russia_outside', 'ukraine_inside', 'geoblock', 'block', 'porn', 'news', 'anime',
	'youtube', 'discord', 'meta', 'twitter', 'hdrezka', 'tiktok', 'telegram', 'cloudflare', 'google_ai', 'google_play',
	'hodca', 'roblox', 'hetzner', 'ovh', 'digitalocean', 'cloudfront' ];

var MODES = { proxy: 'Прокси', vpn: 'VPN-интерфейс', block: 'Блокировка', exclusion: 'Исключение' };

function status(cmd) {
	return fs.exec(BIN, [ cmd || 'luci' ]).then(function(r) { return JSON.parse(r.stdout); }).catch(function() { return null; });
}

function badge(text, color) {
	return E('span', { style: 'display:inline-block;padding:1px 8px;border-radius:10px;color:#fff;background:' + color }, [ text ]);
}

function row(title, value) {
	return E('tr', { 'class': 'tr' }, [
		E('td', { 'class': 'td left', style: 'width:35%' }, [ title ]),
		E('td', { 'class': 'td left' }, Array.isArray(value) ? value : [ value ])
	]);
}

function sectionState(s) {
	if (s.mode == 'block') return 'сайты из списков закрыты';
	if (s.mode == 'exclusion') return 'сайты из списков идут напрямую';
	if (!s.count) return badge(s.why || 'нет ключа', '#c62828');
	var where = s.count > 1 ? ' сервер ' + s.now + ' из ' + s.count : '';
	return s.delay > 0 ? [ badge(s.delay + ' мс', '#2e7d32'), where ] : [ badge('нет ответа', '#ef6c00'), where ];
}

function renderStatus(st) {
	if (!st)
		return E('p', {}, [ 'Не удалось узнать состояние движка.' ]);
	var core = st.core || {};
	return E('table', { 'class': 'table' }, [
		row('Движок', st.running ? [ badge('работает', '#2e7d32'), core.version ? ' версия ' + core.version : '' ] : badge('остановлен', '#c62828')),
		row('DNS роутера', st.dns ? 'идёт через движок' : 'мимо движка'),
		row('Открыто соединений', String(core.connections || 0))
	].concat((core.sections || []).map(function(s) { return row(s.name, sectionState(s)); })));
}

function lines(value, check) {
	var bad = String(value || '').split(/\n/).map(function(l) { return l.replace(/(#|\/\/).*$/, ''); }).join(' ')
		.split(/[\s,]+/).filter(function(w) { return w && !check(w); });
	return bad.length ? 'Не подходит: ' + bad.slice(0, 3).join(', ') : true;
}

function isDomain(w) { return /^[^\s\/:*<>"']+$/.test(w.replace(/^\*?\./, '')); }

function isSubnet(w) {
	var m = w.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)(?:\/(\d+))?$/);
	return !!m && m.slice(1, 5).every(function(x) { return +x < 256; }) && (m[5] == null || (+m[5] > 0 && +m[5] < 33));
}

function isListUrl(section_id, v) {
	if (!v) return true;
	if (!/^https?:\/\/\S+$/.test(v)) return 'Нужна ссылка, которая начинается с https://';
	return /\.(srs|json)$/.test(v) ? 'Списки .srs и .json движок не читает, нужен текстовый' : true;
}

return view.extend({
	load: function() {
		return Promise.all([ status(), uci.load('podkop') ]);
	},

	render: function(data) {
		var box = E('div', {}, [ renderStatus(data[0]) ]), m, s, o;
		var show = function(st) { dom.content(box, renderStatus(st)); };

		poll.add(function() { return status().then(show); }, 10);

		m = new form.Map('podkop', null);

		s = m.section(form.GridSection, 'section', 'Секции',
			'Секция решает, какие сайты и каким путём открывать. Если сайт есть в нескольких секциях, работает верхняя.');
		s.addremove = true;
		s.sortable = true;
		s.nodescriptions = true;
		s.modaltitle = function(id) { return 'Секция ' + id; };

		s.tab('conn', 'Подключение');
		s.tab('lists', 'Что направлять');

		o = s.taboption('conn', form.ListValue, 'connection_type', 'Тип');
		Object.keys(MODES).forEach(function(k) { o.value(k, MODES[k]); });
		o.default = 'proxy';
		o.rmempty = false;
		o.textvalue = function(id) { return MODES[this.cfgvalue(id) || 'proxy'] || ''; };

		o = s.taboption('conn', form.ListValue, 'proxy_config_type', 'Серверы');
		o.value('url', 'Одна ссылка');
		o.value('urltest', 'Несколько, самый быстрый');
		o.value('selector', 'Несколько, выбор вручную');
		o.value('outbound', 'Настройки в формате JSON');
		o.default = 'url';
		o.rmempty = false;
		o.modalonly = true;
		o.depends('connection_type', 'proxy');

		o = s.taboption('conn', form.TextValue, 'proxy_string', 'Ссылка', 'vless, trojan, ss, hysteria2 или socks5.');
		o.rows = 4;
		o.wrap = 'soft';
		o.modalonly = true;
		o.depends({ connection_type: 'proxy', proxy_config_type: 'url' });
		o.validate = function(id, v) { return !v || /^[a-z0-9]+:\/\/\S+\s*$/i.test(v.trim()) ? true : 'Нужна одна ссылка целиком'; };

		[ 'urltest', 'selector' ].forEach(function(t) {
			o = s.taboption('conn', form.DynamicList, t + '_proxy_links', 'Ссылки');
			o.modalonly = true;
			o.depends({ connection_type: 'proxy', proxy_config_type: t });
		});

		o = s.taboption('conn', form.Value, 'urltest_check_interval', 'Проверять серверы каждые', 'Например 3m или 10m.');
		o.placeholder = '3m';
		o.modalonly = true;
		o.depends({ connection_type: 'proxy', proxy_config_type: 'urltest' });
		o.validate = function(id, v) { return !v || /^\d+[smhd]$/.test(v) ? true : 'Например 3m'; };

		o = s.taboption('conn', form.Value, 'urltest_tolerance', 'Менять сервер, если новый быстрее на, мс');
		o.placeholder = '50';
		o.datatype = 'range(0,10000)';
		o.modalonly = true;
		o.depends({ connection_type: 'proxy', proxy_config_type: 'urltest' });

		o = s.taboption('conn', form.TextValue, 'outbound_json', 'JSON', 'Один сервер, как в разделе outbounds у sing-box.');
		o.rows = 10;
		o.monospace = true;
		o.modalonly = true;
		o.depends({ connection_type: 'proxy', proxy_config_type: 'outbound' });
		o.validate = function(id, v) { try { if (v) JSON.parse(v); return true; } catch (e) { return 'В JSON ошибка'; } };

		o = s.taboption('conn', widgets.DeviceSelect, 'interface', 'Интерфейс VPN');
		o.noaliases = true;
		o.modalonly = true;
		o.depends('connection_type', 'vpn');

		o = s.taboption('lists', form.MultiValue, 'community_lists', 'Готовые наборы');
		var known = LISTS.slice();
		uci.sections('podkop', 'section', function(x) {
			L.toArray(x.community_lists).forEach(function(v) { if (known.indexOf(v) < 0) known.push(v); });
		});
		known.forEach(function(v) { o.value(v); });
		o.modalonly = true;

		[ [ 'domain', 'Свои домены', isDomain ], [ 'subnet', 'Свои подсети', isSubnet ] ].forEach(function(k) {
			var type = 'user_' + k[0] + '_list_type', name = 'user_' + k[0] + 's';
			o = s.taboption('lists', form.ListValue, type, k[1]);
			o.value('disabled', 'Нет');
			o.value('dynamic', 'По одному');
			o.value('text', 'Списком');
			o.default = 'disabled';
			o.rmempty = false;
			o.modalonly = true;

			o = s.taboption('lists', form.DynamicList, name, ' ');
			o.modalonly = true;
			o.depends(type, 'dynamic');
			o.validate = function(id, v) { return lines(v, k[2]); };

			o = s.taboption('lists', form.TextValue, name + '_text', ' ', 'Через пробел, запятую или с новой строки.');
			o.rows = 8;
			o.modalonly = true;
			o.depends(type, 'text');
			o.validate = function(id, v) { return lines(v, k[2]); };
		});

		o = s.taboption('lists', form.DynamicList, 'remote_domain_lists', 'Списки доменов по ссылке');
		o.modalonly = true;
		o.validate = isListUrl;

		o = s.taboption('lists', form.DynamicList, 'remote_subnet_lists', 'Списки подсетей по ссылке');
		o.modalonly = true;
		o.validate = isListUrl;

		o = s.taboption('lists', form.DynamicList, 'fully_routed_ips', 'Устройства целиком',
			'Весь трафик устройства с этим адресом пойдёт через секцию.');
		o.modalonly = true;
		o.depends('connection_type', 'proxy');
		o.depends('connection_type', 'vpn');
		o.validate = function(id, v) { return lines(v, isSubnet); };

		s = m.section(form.NamedSection, 'settings', 'settings', 'Общие настройки');

		o = s.option(form.ListValue, 'dns_type', 'Тип DNS');
		o.value('doh', 'DoH (шифрованный)');
		o.value('dot', 'DoT (шифрованный)');
		o.value('udp', 'Обычный UDP');
		o.rmempty = false;

		o = s.option(form.Value, 'dns_server', 'Сервер DNS');
		o.placeholder = '1.1.1.1';
		o.rmempty = false;

		o = s.option(form.Value, 'bootstrap_dns_server', 'Запасной DNS', 'По нему движок узнаёт адреса серверов.');
		o.datatype = 'ip4addr';
		o.rmempty = false;

		o = s.option(form.ListValue, 'update_interval', 'Обновлять списки');
		[ [ '1h', 'каждый час' ], [ '3h', 'каждые 3 часа' ], [ '12h', 'каждые 12 часов' ], [ '1d', 'раз в день' ], [ '3d', 'раз в 3 дня' ] ]
			.forEach(function(v) { o.value(v[0], v[1]); });
		var cur = uci.get('podkop', 'settings', 'update_interval');
		if (cur && [ '1h', '3h', '12h', '1d', '3d' ].indexOf(cur) < 0) o.value(cur);

		o = s.option(form.Flag, 'download_lists_via_proxy', 'Скачивать списки через секцию');
		o = s.option(form.ListValue, 'download_lists_via_proxy_section', 'Через какую');
		uci.sections('podkop', 'section', function(x) { o.value(x['.name']); });
		o.depends('download_lists_via_proxy', '1');

		o = s.option(form.DynamicList, 'routing_excluded_ips', 'Не трогать устройства', 'Адреса, которые всегда ходят напрямую.');
		o.validate = function(id, v) { return lines(v, isSubnet); };

		var act = function(cmd) {
			return ui.createHandlerFn(this, function() {
				return cmd().catch(function(e) { ui.addNotification(null, E('p', {}, [ 'Не получилось: ' + e.message ]), 'danger'); });
			});
		};
		var buttons = E('div', { style: 'margin:1em 0' }, [
			E('button', { 'class': 'btn cbi-button cbi-button-action', click: act(function() { return status('luci_test').then(show); }) }, [ 'Проверить серверы' ]), ' ',
			E('button', { 'class': 'btn cbi-button', click: act(function() {
				return fs.exec(BIN, [ 'restart' ]).then(function() { return status().then(show); });
			}) }, [ 'Перезапустить' ]), ' ',
			E('button', { 'class': 'btn cbi-button', click: act(function() {
				return fs.exec(BIN, [ 'check_logs' ]).then(function(r) {
					ui.showModal('Журнал движка', [
						E('pre', { style: 'max-height:60vh;overflow:auto;white-space:pre-wrap' }, [ r.stdout || 'Пусто' ]),
						E('div', { 'class': 'right' }, [ E('button', { 'class': 'btn', click: ui.hideModal }, [ 'Закрыть' ]) ])
					]);
				});
			}) }, [ 'Журнал' ])
		]);

		return m.render().then(function(node) {
			return E('div', {}, [
				E('h2', {}, [ 'tim-core' ]),
				E('div', { 'class': 'cbi-map-descr' }, [ 'Лёгкая замена podkop и sing-box. Если роутер привязан к кабинету, изменения отсюда появятся и там.' ]),
				E('div', { 'class': 'cbi-section' }, [ E('h3', {}, [ 'Сейчас' ]), box, buttons ]),
				node
			]);
		});
	}
});
