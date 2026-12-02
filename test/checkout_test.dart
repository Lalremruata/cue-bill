import 'dart:io';
import 'dart:typed_data';

import 'package:cue_bill/data/database.dart';
import 'package:cue_bill/data/models.dart';
import 'package:cue_bill/data/store.dart';
import 'package:cue_bill/services/analytics.dart';
import 'package:cue_bill/services/checkout.dart';
import 'package:cue_bill/services/excel_export.dart';
import 'package:cue_bill/services/receipt.dart';
import 'package:cue_bill/services/receipt_pdf.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Directory dir;
  late AppStore store;

  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cuebill_test');
    store = await AppStore.open(dbPath: '${dir.path}/test.sqlite', factory: databaseFactoryFfi, filesDir: dir.path);
  });

  tearDown(() async {
    await store.close();
    await dir.delete(recursive: true);
  });

  test('seeds menu, tables and settings on first run', () {
    expect(store.menu.length, 16);
    expect(store.activeTables.first.name, 'Pool Table');
    expect(store.activeTables.where((t) => t.isPool).length, 1);
    expect(store.activeTables.last.name, 'Table 5');
    expect(store.activeTables.where((t) => t.isTakeaway), isEmpty);
    expect(store.takeawayOrders, isEmpty);
    expect(store.settings.invoiceFooter, 'Thank you! Come back for another frame.');
  });

  test('a pool table bill matches the design example (₹911)', () async {
    final table = store.activeTables.first;
    final session = await store.ensureSession(table);
    final menu = {for (final m in store.menu) m.name: m};
    await store.addItem(table, menu['Chicken momo (8 pc)']!, 2);
    await store.addItem(table, menu['Cold coffee']!, 2);
    await store.addItem(table, menu['French fries']!);

    // Played 1h 24m at ₹200/hr → billed 1h 30m = ₹300.
    final start = DateTime(2026, 11, 6, 20, 34);
    session
      ..timerStartedAt = start
      ..hourlyRate = 200
      ..timerStoppedAt = start.add(const Duration(minutes: 84));

    final calc = store.calcFor(table)!;
    expect(calc.billedMinutes, 90);
    expect(calc.poolAmount, 300);
    expect(calc.itemsSubtotal, 530);
    expect(calc.totals.total, 911);

    store.settings.upiId = 'example@upi';
    final preview = Checkout.preview(
      settings: store.settings,
      calc: calc,
      tableName: table.name,
      options: const CheckoutOptions(paymentMethod: 'upi'),
    );
    expect(preview.lines.first.qty, '1.5 h');
    expect(preview.lines.first.note, '8:34 PM – 9:58 PM · played 1h 24m, billed 1h 30m');
    expect(preview.upiUri, contains('am=911.00'));
  });

  test('completing a sale saves the invoice, closes the table and bumps the number', () async {
    final table = store.activeTables.firstWhere((t) => t.name == 'Table 1');
    await store.addItem(table, store.menu.first, 3);
    final before = store.settings.nextInvoiceNumber;

    final invoice = await store.completeSale(table, const CheckoutOptions(paymentMethod: 'cash', discountPercent: 10));
    expect(invoice.number, 'INV-${before.toString().padLeft(5, '0')}');
    expect(store.sessionFor(table), isNull);
    expect(store.settings.nextInvoiceNumber, before + 1);
    expect(invoice.items.single.qty, 3);
    expect(invoice.discountPercent, 10);

    final saved = await store.recentInvoices();
    expect(saved.single.number, invoice.number);
    expect(saved.single.items.length, 1);

    // Nothing to bill → refused.
    await store.ensureSession(table);
    expect(() => store.completeSale(table, const CheckoutOptions()), throwsA(isA<CueBillException>()));

    // Receipt PDFs build for both formats.
    final receipt = ReceiptData.fromInvoice(saved.single);
    expect((await ReceiptPdf.build(receipt, ReceiptFormat.roll80)).length, greaterThan(1000));
    expect((await ReceiptPdf.build(receipt, ReceiptFormat.a4)).length, greaterThan(1000));
  });

  test('sample sales feed the dashboard and reports', () async {
    final created = await store.loadSampleSales();
    expect(created, greaterThan(400));
    final (from, to) = SalesAnalytics.lastDays(7);
    final a = await store.analytics(from, to);
    final s = a.summary();
    expect(s.invoices, greaterThan(50));
    expect(s.revenue, greaterThan(0));
    expect(a.daily().length, 7);
    expect(a.mix().first.key, 'pool');
    final items = a.items();
    expect(items.any((r) => r.isPool), isTrue);
    expect(items.map((r) => r.rating).toSet(), isNotEmpty);
    expect(a.busyHours().length, 12);

    expect(ExcelExport.items(items, from, to).length, greaterThan(1000));
    expect(ExcelExport.daily(a.daily()).length, greaterThan(1000));
    expect(ExcelExport.invoices(a.invoices).length, greaterThan(1000));
  });

  test('backup and restore round trip', () async {
    await store.addItem(store.activeTables[2], store.menu.first);
    await store.completeSale(store.activeTables[2], const CheckoutOptions());
    final bytes = await store.backupBytes();
    await store.loadSampleSales();
    expect(store.invoiceCount, greaterThan(1));
    await store.restore(bytes);
    expect(store.invoiceCount, 1);
    expect(() => store.restore(Uint8List.fromList(List<int>.filled(200, 7))), throwsA(isA<CueBillException>()));
  });

  test('a booked table: countdown, extend, adjust with reason, and the invoice keeps the booking', () async {
    final table = store.activeTables.first;
    await store.startTimer(table, bookedMinutes: 60);
    final s = store.sessionFor(table)!;
    expect(s.bookedMinutes, 60);
    expect(s.events.single.type, 'start');

    // Pretend 66 minutes have been played: 6 over, past the 5 free minutes.
    s.timerStartedAt = DateTime.now().subtract(const Duration(minutes: 66));
    expect(s.bookingState(5), BookingState.over);
    expect(store.calcFor(table)!.billedMinutes, 75);

    await store.extendBooking(table, 30);
    expect(s.bookedMinutes, 90);
    expect(s.bookingState(5), BookingState.ok);
    expect(store.calcFor(table)!.billedMinutes, 90);
    expect(s.bookingState(30), BookingState.warning);

    // Cutting played time or the booking needs a reason; adding time does not.
    expect(
      () => store.adjustTimer(table, bookedMinutes: 90, playedDeltaMinutes: -10),
      throwsA(isA<CueBillException>()),
    );
    expect(() => store.adjustTimer(table, bookedMinutes: 60), throwsA(isA<CueBillException>()));
    await store.adjustTimer(table, bookedMinutes: 120);
    expect(s.bookedMinutes, 120);
    await store.adjustTimer(table, bookedMinutes: 120, playedDeltaMinutes: -10, reason: 'Started late');
    expect((s.elapsedSeconds() / 60).round(), 56);
    expect(s.events.last.note, 'Started late');
    expect(
      () => store.adjustTimer(table, bookedMinutes: 120, playedDeltaMinutes: -500, reason: 'x'),
      throwsA(isA<CueBillException>()),
    );

    await store.stopTimer(table);
    expect(s.bookingState(5), BookingState.none);
    final invoice = await store.completeSale(table, const CheckoutOptions(paymentMethod: 'cash'));
    expect(invoice.poolBookedMinutes, 120);
    expect(invoice.poolBilledMinutes, 120);
    final saved = (await store.recentInvoices()).single;
    expect(saved.poolBookedMinutes, 120);
    expect(ReceiptData.fromInvoice(saved).lines.first.note, contains('booked 2h, played 5'));

    // History survives a reload of an open table.
    final t2 = store.activeTables[1];
    await store.startTimer(t2);
    await store.pauseTimer(t2);
    await store.reload();
    expect(store.sessionFor(t2)!.events.map((e) => e.type), ['start', 'pause']);
    expect(store.sessionFor(t2)!.isBooked, isFalse);
  });

  test('dashboard pool hours count tables still playing, and only once after checkout', () async {
    final (from, to) = SalesAnalytics.lastDays(1);
    await store.saveTable(RestaurantTable(name: 'Pool Table 2', type: 'pool', sort: 1));
    final pool = store.activeTables.where((t) => t.isPool).toList();
    expect(store.livePoolSeconds(), 0);
    expect(store.poolTablesPlaying, 0);

    await store.startTimer(pool[0]);
    store.sessionFor(pool[0])!.timerStartedAt = DateTime.now().subtract(const Duration(minutes: 45));
    await store.startTimer(pool[1]);
    store.sessionFor(pool[1])!.timerStartedAt = DateTime.now().subtract(const Duration(minutes: 30));
    await store.pauseTimer(pool[1]);

    // Not paid yet: the invoices show nothing, the live time shows both tables.
    expect((await store.analytics(from, to)).summary().poolHours, 0);
    expect((store.livePoolSeconds() / 60).round(), 75);
    expect(store.poolTablesPlaying, 1); // the paused one is not playing
    final occupancy = (await store.analytics(from, to)).poolOccupancy(liveMinutes: 75);
    expect(occupancy, greaterThan(0));

    // Paid: the time moves onto the invoice and leaves the live count.
    await store.stopTimer(pool[0]);
    await store.completeSale(pool[0], const CheckoutOptions(paymentMethod: 'cash'));
    expect((await store.analytics(from, to)).summary().poolHours, 0.8);
    expect((store.livePoolSeconds() / 60).round(), 30);
  });

  test('open play turns into a booking when time is added', () async {
    final table = store.activeTables.first;
    await store.startTimer(table, bookedMinutes: 0);
    final s = store.sessionFor(table)!;
    expect(s.bookedMinutes, isNull);
    s.timerStartedAt = DateTime.now().subtract(const Duration(minutes: 50));
    await store.extendBooking(table, 30); // 50 played → 60 in blocks, + 30
    expect(s.bookedMinutes, 90);
  });

  test('typing a quantity sets it, and 0 removes the line', () async {
    final table = store.activeTables[2];
    await store.addItem(table, store.menu.first);
    await store.setQty(table, store.menu.first.id!, 12);
    expect(store.sessionFor(table)!.items.single.qty, 12);
    expect(store.lastTouched?.menuItemId, store.menu.first.id);
    await store.setQty(table, store.menu.first.id!, 0);
    expect(store.sessionFor(table)!.items, isEmpty);
  });

  test('a version 1 database is upgraded', () async {
    final path = '${dir.path}/v1.sqlite';
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE restaurant_tables (id INTEGER PRIMARY KEY, name TEXT, type TEXT, is_active INTEGER)',
          );
          await db.execute(
            'CREATE TABLE table_sessions (id INTEGER PRIMARY KEY, restaurant_table_id INTEGER, status TEXT)',
          );
          await db.execute(
            'CREATE TABLE invoices (id INTEGER PRIMARY KEY, number TEXT, table_session_id INTEGER, table_name TEXT)',
          );
        },
      ),
    );
    await old.close();
    final db = await AppDatabase.open(path, databaseFactoryFfi);
    Future<Set<Object?>> cols(String t) async =>
        (await db.rawQuery('PRAGMA table_info($t)')).map((r) => r['name']).toSet();
    expect(await cols('table_sessions'), contains('booked_minutes'));
    expect(await cols('invoices'), containsAll(['pool_booked_minutes', 'order_type', 'customer_id']));
    expect(await cols('customers'), containsAll(['name', 'phone', 'discount_percent', 'is_active']));
    expect(await cols('session_events'), containsAll(['type', 'minutes', 'note', 'at']));
    await db.close();
  });

  test('upgrading to version 3 marks past takeaway invoices', () async {
    final path = '${dir.path}/v2.sqlite';
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE restaurant_tables (id INTEGER PRIMARY KEY, name TEXT, type TEXT, is_active INTEGER)',
          );
          await db.execute(
            'CREATE TABLE table_sessions (id INTEGER PRIMARY KEY, restaurant_table_id INTEGER, status TEXT)',
          );
          await db.execute(
            'CREATE TABLE invoices (id INTEGER PRIMARY KEY, number TEXT, table_session_id INTEGER, table_name TEXT)',
          );
          await db.insert('restaurant_tables', {'id': 1, 'name': 'Table 1', 'type': 'dining'});
          // Renamed since the sale: found through its session, not its name.
          await db.insert('restaurant_tables', {'id': 2, 'name': 'Parcel', 'type': 'takeaway'});
          await db.insert('table_sessions', {'id': 10, 'restaurant_table_id': 1});
          await db.insert('table_sessions', {'id': 11, 'restaurant_table_id': 2});
          await db.insert('invoices', {'number': 'A', 'table_session_id': 10, 'table_name': 'Table 1'});
          await db.insert('invoices', {'number': 'B', 'table_session_id': 11, 'table_name': 'Takeaway'});
          // Sample sales have no session: matched by table name.
          await db.insert('invoices', {'number': 'C', 'table_session_id': null, 'table_name': 'Parcel'});
          await db.insert('invoices', {'number': 'D', 'table_session_id': null, 'table_name': 'Table 1'});
        },
      ),
    );
    await old.close();
    final db = await AppDatabase.open(path, databaseFactoryFfi);
    final rows = await db.query('invoices', columns: ['number', 'order_type'], orderBy: 'number');
    expect(
      {for (final r in rows) r['number']: r['order_type']},
      {'A': 'dine_in', 'B': 'takeaway', 'C': 'takeaway', 'D': 'dine_in'},
    );
    await db.close();
  });

  test('takeaway orders need no table: named for the customer, open side by side, put away once done', () async {
    await expectLater(store.newTakeaway(name: '  '), throwsA(isA<CueBillException>()));
    expect(store.takeawayOrders, isEmpty);
    final regular = await store.saveCustomer(Customer(name: 'Lalpeka', phone: '98765 43210', discountPercent: 10));

    final first = await store.newTakeaway(name: ' Ravi ', phone: '+91 98765-00000');
    final second = await store.newTakeaway(name: 'Mama');
    final third = await store.newTakeaway(name: regular.name, phone: regular.phone, customerId: regular.id);
    expect([first.name, second.name, third.name], ['Ravi', 'Mama', 'Lalpeka']);
    expect([for (final t in store.takeawayOrders) t.name], ['Ravi', 'Mama', 'Lalpeka']);
    expect(store.activeTables.any((t) => t.isTakeaway), isFalse);
    final s = store.sessionFor(first)!;
    expect([s.customerName, s.customerPhone, s.customerId], ['Ravi', '9876500000', null]);
    expect(store.sessionFor(second)!.customerPhone, isNull);
    expect(store.sessionFor(third)!.customerId, regular.id);

    final menu = {for (final m in store.menu) m.name: m};
    await store.addItem(first, menu['Pork chowmein']!, 2);
    await store.addItem(second, menu['Cold coffee']!);
    final calc = store.calcFor(first)!;
    expect(calc.isPool, isFalse);
    expect(calc.itemsSubtotal, 300);

    final invoice = await store.completeSale(
      first,
      CheckoutOptions(paymentMethod: 'cash', customerName: s.customerName, customerPhone: s.customerPhone),
    );
    expect(invoice.tableName, 'Ravi');
    expect(invoice.customerName, 'Ravi');
    expect(invoice.customerPhone, '9876500000');
    expect(invoice.orderType, 'takeaway');
    await store.clearTable(third);
    expect([for (final t in store.takeawayOrders) t.name], ['Mama']);

    // Still open after a restart, customer and all; billed and cancelled ones stay put away.
    await store.reload();
    expect([for (final t in store.takeawayOrders) t.name], ['Mama']);
    final kept = store.sessionFor(store.takeawayOrders.single)!;
    expect(kept.items.single.qty, 1);
    expect(kept.customerName, 'Mama');
  });

  test('upgrading to version 4 puts away the old Takeaway table unless it has an order open', () async {
    final path = '${dir.path}/v3.sqlite';
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 3,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE restaurant_tables (id INTEGER PRIMARY KEY, name TEXT, type TEXT, is_active INTEGER)',
          );
          await db.execute(
            'CREATE TABLE table_sessions (id INTEGER PRIMARY KEY, restaurant_table_id INTEGER, status TEXT)',
          );
          await db.execute('CREATE TABLE invoices (id INTEGER PRIMARY KEY, number TEXT)');
          await db.insert('restaurant_tables', {'id': 1, 'name': 'Table 1', 'type': 'dining', 'is_active': 1});
          await db.insert('restaurant_tables', {'id': 2, 'name': 'Takeaway', 'type': 'takeaway', 'is_active': 1});
          await db.insert('restaurant_tables', {'id': 3, 'name': 'Parcel', 'type': 'takeaway', 'is_active': 1});
          await db.insert('table_sessions', {'restaurant_table_id': 2, 'status': 'closed'});
          await db.insert('table_sessions', {'restaurant_table_id': 3, 'status': 'open'});
        },
      ),
    );
    await old.close();
    final db = await AppDatabase.open(path, databaseFactoryFfi);
    final rows = await db.query('restaurant_tables', orderBy: 'id');
    expect([for (final r in rows) r['is_active']], [1, 0, 1]);
    await db.close();
  });

  test('takeaway and dine-in sales are saved and reported separately', () async {
    final dining = store.activeTables.firstWhere((t) => t.name == 'Table 1');
    final takeaway = await store.newTakeaway(name: 'Ravi');
    final pool = store.activeTables.firstWhere((t) => t.isPool);
    final menu = {for (final m in store.menu) m.name: m};

    await store.addItem(dining, menu['Chicken momo (8 pc)']!, 2); // 240
    await store.addItem(takeaway, menu['Pork chowmein']!, 3); // 450
    await store.addItem(pool, menu['Cold coffee']!); // 100
    final a = await store.completeSale(dining, const CheckoutOptions(paymentMethod: 'cash'));
    final b = await store.completeSale(takeaway, const CheckoutOptions(paymentMethod: 'upi'));
    final c = await store.completeSale(pool, const CheckoutOptions(paymentMethod: 'cash'));
    expect([a.orderType, b.orderType, c.orderType], ['dine_in', 'takeaway', 'dine_in']);
    expect((await store.recentInvoices()).where((i) => i.isTakeaway).single.number, b.number);

    final now = DateTime.now();
    final all = await store.analytics(now, now);
    final out = await store.analytics(now, now, orderType: 'takeaway');
    final dineIn = await store.analytics(now, now, orderType: 'dine_in');
    expect(out.summary().invoices, 1);
    expect([for (final l in out.sales()) l.name], ['Pork chowmein']);
    expect(dineIn.summary().invoices, 2);
    expect([for (final l in dineIn.sales()) l.name], containsAll(['Chicken momo (8 pc)', 'Cold coffee']));

    final today = all.daily().last;
    expect(today.takeaway, 450);
    expect(today.dineIn, 340);
    expect(today.dineIn + today.takeaway, today.food + today.drinks + today.snacks);
  });

  test('regular customers: saved, searched, linked to sales, with older sales matched by phone', () async {
    final pek = await store.saveCustomer(Customer(name: ' Lalpeka ', phone: '+91 98765-43210', discountPercent: 10));
    await store.saveCustomer(Customer(name: 'Mami', phone: '9000000001'));
    expect(pek.name, 'Lalpeka');
    expect(pek.phone, '9876543210');
    expect(store.searchCustomers('98765').map((c) => c.name), ['Lalpeka']);
    expect(store.searchCustomers('+91 98765 43210').map((c) => c.name), ['Lalpeka']);
    expect(store.searchCustomers('mam').map((c) => c.name), ['Mami']);
    expect(store.searchCustomers(''), isEmpty);
    expect(store.customerByPhone('098765 43210')?.id, pek.id);

    // The phone must be unique.
    expect(() => store.saveCustomer(Customer(name: 'Someone', phone: '9876543210')), throwsA(isA<CueBillException>()));

    // A sale before Lalpeka was picked (typed phone only), then one linked at checkout.
    await store.addItem(store.activeTables[2], store.menu.first);
    final before = await store.completeSale(
      store.activeTables[2],
      const CheckoutOptions(paymentMethod: 'cash', customerName: 'Pek', customerPhone: '98765 43210'),
    );
    await store.addItem(store.activeTables[3], store.menu.first, 2);
    final linked = await store.completeSale(
      store.activeTables[3],
      CheckoutOptions(paymentMethod: 'upi', discountPercent: 10, customerName: 'Lalpeka', customerId: pek.id),
    );
    expect(before.customerId, isNull);
    expect(linked.customerId, pek.id);

    final stats = await store.customerStats(pek);
    expect(stats.visits, 2);
    expect(stats.spend, before.total + linked.total);
    expect(stats.lastVisit?.millisecondsSinceEpoch, linked.paidAt.millisecondsSinceEpoch);
    expect((await store.customerInvoices(pek)).map((i) => i.number), [linked.number, before.number]);
    expect((await store.customerStatsAll()).keys, [pek.id]);

    // Reloaded from the database, and deleting frees the phone but keeps the invoices.
    await store.reload();
    expect(store.customerById(pek.id)?.discountPercent, 10);
    await store.deleteCustomer(store.customerById(pek.id)!);
    expect(store.customers.map((c) => c.name), ['Mami']);
    await store.saveCustomer(Customer(name: 'New Pek', phone: '9876543210'));
    final inv = await store.recentInvoices(search: 'Lalpeka');
    expect(inv.single.customerId, pek.id);
  });

  test('pool rate uses happy hour, then the table rate, then the default', () {
    final s = BusinessSettings(happyHourEnabled: true, happyHourRate: 150, poolRatePerHour: 200);
    final t = RestaurantTable(name: 'P', type: 'pool', hourlyRate: 250);
    expect(s.poolRateFor(t, DateTime(2026, 1, 1, 13)), 150);
    expect(s.poolRateFor(t, DateTime(2026, 1, 1, 16)), 250);
    expect(s.poolRateFor(RestaurantTable(name: 'Q', type: 'pool'), DateTime(2026, 1, 1, 18)), 200);
  });

  test('clearing sales history keeps the menu, tables, regulars, bookings to come and invoice numbering', () async {
    final regular = await store.saveCustomer(Customer(name: 'Lalpeka', phone: '98765 43210', discountPercent: 10));
    await store.updateSettings((s) => s.name = 'Cue Club');
    const cash = CheckoutOptions(paymentMethod: 'cash');
    final dining = store.activeTables[2];
    await store.addItem(dining, store.menu.first, 2);
    expect((await store.completeSale(dining, cash)).number, 'INV-00001');
    final takeaway = await store.newTakeaway(name: 'Ravi');
    await store.addItem(takeaway, store.menu[3]);
    await store.completeSale(takeaway, cash);

    final pool = store.activeTables.firstWhere((t) => t.isPool);
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    await store.saveBooking(Booking(tableId: pool.id!, customerName: 'Mama', startAt: tomorrow, minutes: 60));
    final dropped = await store.saveBooking(
      Booking(tableId: pool.id!, customerName: 'Zova', startAt: tomorrow.add(const Duration(hours: 3)), minutes: 60),
    );
    await store.cancelBooking(dropped);

    // Not while anything is open.
    await store.addItem(store.activeTables[3], store.menu.first);
    expect(store.hasOpenOrders, isTrue);
    await expectLater(store.resetData(ResetScope.sales), throwsA(isA<CueBillException>()));
    expect(store.invoiceCount, 2);
    await store.clearTable(store.activeTables[3]);

    await store.resetData(ResetScope.sales);
    await store.reload();
    expect(store.invoiceCount, 0);
    expect(await store.recentInvoices(), isEmpty);
    expect(await store.customerInvoices(regular), isEmpty);
    expect(store.menu.length, 16);
    expect([for (final c in store.customers) c.name], ['Lalpeka']);
    expect(store.settings.name, 'Cue Club');
    expect([for (final b in store.bookings) b.customerName], ['Mama']);
    expect(await store.bookingsOn(tomorrow), hasLength(1), reason: 'the cancelled booking is gone');
    expect(store.activeTables.map((t) => t.name), contains(dining.name));

    // Numbering carries on, so no two bills share a number.
    await store.addItem(dining, store.menu.first);
    expect((await store.completeSale(dining, cash)).number, 'INV-00003');
  });

  test('starting over puts back the first-run data but keeps the Google Drive backup settings', () async {
    await store.saveCustomer(Customer(name: 'Lalpeka'));
    await store.saveTable(RestaurantTable(name: 'Pool Table 2', type: 'pool', sort: 1));
    await store.updateSettings((s) {
      s.name = 'Cue Club';
      s.nextInvoiceNumber = 500;
      s.driveAutoBackup = false;
      s.driveFolderId = 'folder-1';
    });
    final pool = store.activeTables.firstWhere((t) => t.isPool);
    await store.saveBooking(
      Booking(
        tableId: pool.id!,
        customerName: 'Mama',
        startAt: DateTime.now().add(const Duration(days: 1)),
        minutes: 60,
      ),
    );
    const cash = CheckoutOptions(paymentMethod: 'cash');
    await store.addItem(store.activeTables[2], store.menu.first);
    expect((await store.completeSale(store.activeTables[2], cash)).number, 'INV-00500');

    await store.resetData(ResetScope.everything);
    for (var pass = 0; pass < 2; pass++) {
      expect(store.invoiceCount, 0);
      expect(store.customers, isEmpty);
      expect(store.bookings, isEmpty);
      expect(store.menu.length, 16);
      expect(store.activeTables.first.name, 'Pool Table');
      expect(store.activeTables.where((t) => t.isPool).length, 1);
      expect(store.settings.name, 'Your Restaurant Name');
      expect(store.settings.nextInvoiceNumber, 1);
      expect(store.settings.driveAutoBackup, isFalse);
      expect(store.settings.driveFolderId, 'folder-1');
      await store.reload(); // and the same after a restart
    }
    await store.addItem(store.activeTables[2], store.menu.first);
    expect((await store.completeSale(store.activeTables[2], cash)).number, 'INV-00001');
  });
}
