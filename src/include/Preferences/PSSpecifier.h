// insulation-extras | PSSpecifier 最小声明
#import <UIKit/UIKit.h>
#import "PSListController.h"

@interface PSSpecifier : NSObject
+ (instancetype)groupSpecifierWithName:(NSString *)name;
+ (instancetype)emptyGroupSpecifier;
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(PSPCellType)cell
                                    edit:(Class)edit;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
- (void)removePropertyForKey:(NSString *)key;
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
- (void)setValues:(NSArray *)values titles:(NSArray *)titles shortcutDescriptions:(NSArray *)descriptions;
- (id)target;
- (SEL)getter;
- (SEL)setter;
- (NSString *)identifier;
- (void)setIdentifier:(NSString *)identifier;
@end
