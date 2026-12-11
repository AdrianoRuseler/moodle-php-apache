<?php
// Servers are numbered in PMA_HOSTS order: 1 = DB_HOST, 2 = LOGDB_HOST
$cfg['Servers'][1]['auth_type'] = 'config';
$cfg['Servers'][1]['user']      = getenv('DB_USER');
$cfg['Servers'][1]['password']  = getenv('DB_PASS');
$cfg['Servers'][2]['auth_type'] = 'config';
$cfg['Servers'][2]['user']      = getenv('LOGDB_USER');
$cfg['Servers'][2]['password']  = getenv('LOGDB_PASS');
