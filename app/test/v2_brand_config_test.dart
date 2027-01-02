import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/brand/brand_config.dart';

void main() {
  group('SchoolProfile & AppBrandConfig', () {
    test('YNAU default profile exposes expected metadata and strict domain matching', () {
      const SchoolProfile ynau = SchoolProfile.ynau;
      expect(ynau.id, 'ynau');
      expect(ynau.appName, '云农之窗');
      expect(ynau.campusDomainSuffix, 'ynau.edu.cn');
      expect(ynau.enableCampusAdapter, isTrue);
      expect(ynau.enablePaperWorkbench, isTrue);

      expect(ynau.matchesCampusHost('ynau.edu.cn'), isTrue);
      expect(ynau.matchesCampusHost('i.ynau.edu.cn'), isTrue);
      expect(ynau.matchesCampusHost('JW.YNAU.EDU.CN'), isTrue);
      expect(ynau.matchesCampusHost('evil-ynau.edu.cn'), isFalse);
      expect(ynau.matchesCampusHost('ynau.edu.cn.evil.com'), isFalse);
      expect(ynau.matchesCampusHost(''), isFalse);
    });

    test('Generic education profile has zero YNAU coupling', () {
      const SchoolProfile generic = SchoolProfile.generic;
      expect(generic.id, 'generic');
      expect(generic.appName, isNot(contains('云农')));
      expect(generic.campusDomainSuffix, isNull);
      expect(generic.effectiveCampusDomains, isEmpty);
      expect(generic.enableCampusAdapter, isFalse);
      expect(generic.enablePaperWorkbench, isTrue);
      expect(generic.matchesCampusHost('ynau.edu.cn'), isFalse);
    });

    test('AppBrandConfig supports neutral overrides and export file naming', () {
      final AppBrandConfig base = AppBrandConfig.fromProfile(SchoolProfile.generic);
      expect(base.schoolId, 'generic');
      expect(base.timetableIcsFileName('2026-2027-1'), '学窗-课表-2026-2027-1.ics');
      expect(base.backupFileName('20260901'), '学窗-backup-20260901.ynbackup');

      final AppBrandConfig custom = base.copyWith(
        appNameOverride: '自定义学习窗',
        featureOverrides: base.features.copyWith(enablePaperWorkbench: false),
      );
      expect(custom.appName, '自定义学习窗');
      expect(custom.enablePaperWorkbench, isFalse);
      expect(custom.enableCampusAdapter, isFalse);

      final AppBrandConfig ynauCfg = AppBrandConfig.fromProfile(SchoolProfile.ynau);
      expect(ynauCfg.timetableIcsFileName('2025-2026-2'), '云农之窗-课表-2025-2026-2.ics');
    });
  });

  group('BrandRegistry', () {
    test('neutral registry contains only generic profile with zero YNAU hardcoding', () {
      final BrandRegistry registry = BrandRegistry.neutral();
      expect(registry.profiles, hasLength(1));
      expect(registry.contains('ynau'), isFalse);
      expect(registry.activeProfile, SchoolProfile.generic);
      expect(registry.activeConfig.enableCampusAdapter, isFalse);
    });

    test('withDefaults registers generic and ynau and defaults active to ynau', () {
      final BrandRegistry registry = BrandRegistry.withDefaults();
      expect(registry.contains('generic'), isTrue);
      expect(registry.contains('ynau'), isTrue);
      expect(registry.activeProfile, SchoolProfile.ynau);
      expect(registry.activeConfig.appName, '云农之窗');
    });

    test('supports dynamically registering, activating, and unregistering extra schools', () {
      final BrandRegistry registry = BrandRegistry.neutral();
      const SchoolProfile kmust = SchoolProfile(
        id: 'kmust',
        displayName: '昆明理工大学',
        appName: '昆工之窗',
        campusDomainSuffix: 'kust.edu.cn',
        allowedCampusDomains: <String>['kmust.edu.cn'],
        features: BrandFeatureFlags(
          enableCampusAdapter: true,
          enablePaperWorkbench: true,
        ),
      );

      registry.register(kmust);
      expect(registry.contains('kmust'), isTrue);
      registry.activate('kmust');
      expect(registry.activeConfig.appName, '昆工之窗');
      expect(registry.activeConfig.matchesCampusHost('jw.kmust.edu.cn'), isTrue);
      expect(registry.activeConfig.matchesCampusHost('portal.kust.edu.cn'), isTrue);

      expect(registry.resolveOrGeneric('unknown').schoolId, 'generic');
      expect(registry.resolveOrGeneric('kmust').schoolId, 'kmust');

      expect(registry.unregister('kmust'), isTrue);
      expect(registry.activeProfile.id, 'generic');
      expect(() => registry.activate('kmust'), throwsStateError);
    });

    test('rejects invalid profile ids and empty app names', () {
      final BrandRegistry registry = BrandRegistry();
      expect(
        () => registry.register(
          const SchoolProfile(id: 'INVALID ID!', displayName: 'X', appName: 'X'),
        ),
        throwsArgumentError,
      );
      expect(
        () => registry.register(
          const SchoolProfile(id: 'valid_id', displayName: 'X', appName: '   '),
        ),
        throwsArgumentError,
      );
    });
  });
}
