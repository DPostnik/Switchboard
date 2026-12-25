// The app's names from `app-identity.json`, the single source shared with the Mac app and the scripts.
import identity from '../../app-identity.json'

export const APP_IDENTITY = identity
export const APP_NAME = identity.display.name
export const WEB_TITLE = identity.display.webTitle
export const WEB_SHORT_NAME = identity.display.webShortName
export const WEB_DOMAIN = identity.display.webDomain
